import Foundation
import CryptoKit
import Security

/// BASE64URL（RFC 4648 §5，无 `=` 填充）；PKCE 的 code_challenge 用。
public enum OAuth2Base64URL {
    public static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// PKCE（RFC 7636）：`code_verifier` 43–128 个 URL-safe 字符，`code_challenge = BASE64URL(SHA256(verifier))`，method 固定 `S256`。
public struct OAuth2PKCE: Equatable, Hashable, Sendable {
    public static let method = "S256"
    public static let verifierLengthRange = 43...128

    public let codeVerifier: String
    public let codeChallenge: String
    public let codeChallengeMethod: String

    public init(codeVerifier: String) {
        self.codeVerifier = codeVerifier
        self.codeChallenge = Self.challenge(for: codeVerifier)
        self.codeChallengeMethod = Self.method
    }

    /// 生成一组新的 PKCE（随机 verifier + 对应 challenge）。
    public static func generate() -> OAuth2PKCE {
        OAuth2PKCE(codeVerifier: generateCodeVerifier())
    }

    /// 用系统安全随机数（`SecRandomCopyBytes`）生成 URL-safe 随机串；取 32 字节 → 43 个 base64url 字符。
    /// `SecRandomCopyBytes` 失败时退回 `SystemRandomNumberGenerator`（仍然安全随机）。
    public static func randomURLSafeString(byteCount: Int = 32) -> String {
        let count = max(16, byteCount)
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: 0...255, using: &generator)
            }
        }
        return OAuth2Base64URL.encode(Data(bytes))
    }

    /// 生成 `code_verifier`（43 个 URL-safe 字符，落在 RFC 7636 的 43–128 范围内）。
    public static func generateCodeVerifier() -> String {
        randomURLSafeString(byteCount: 32)
    }

    /// 校验 `code_verifier` 是否符合 RFC 7636（长度 43–128，字符集 `[A-Za-z0-9-._~]`）。
    public static func isValidCodeVerifier(_ verifier: String) -> Bool {
        guard verifierLengthRange.contains(verifier.count) else { return false }
        return verifier.unicodeScalars.allSatisfy { scalar in
            let value = scalar.value
            return (value >= 65 && value <= 90)      // A-Z
                || (value >= 97 && value <= 122)     // a-z
                || (value >= 48 && value <= 57)      // 0-9
                || value == 45                       // -
                || value == 46                       // .
                || value == 95                       // _
                || value == 126                      // ~
        }
    }

    /// `code_challenge = BASE64URL(SHA256(code_verifier))`。
    public static func challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return OAuth2Base64URL.encode(Data(digest))
    }

    /// 随机 `state`（防 CSRF；32 字节 → 43 个 URL-safe 字符）。
    public static func generateState() -> String {
        randomURLSafeString(byteCount: 32)
    }
}

/// OAuth2 客户端认证方式（token 端点）。
public enum OAuth2ClientAuthentication: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// 公开客户端：只带 `client_id`，不带 secret（PKCE 原生 App 默认推荐）。
    case none
    /// `client_secret_post`：`client_id` + `client_secret` 放在表单里。
    case clientSecretPost
    /// `client_secret_basic`：`Authorization: Basic base64(formEncode(id):formEncode(secret))`。
    case clientSecretBasic

    public var displayName: String {
        switch self {
        case .none: return "无（公开客户端）"
        case .clientSecretPost: return "client_secret_post（表单）"
        case .clientSecretBasic: return "client_secret_basic（HTTP Basic）"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = ((try? container.decode(String.self)) ?? "none").lowercased()
        switch raw {
        case "client_secret_post", "post", "clientsecretpost":
            self = .clientSecretPost
        case "client_secret_basic", "basic", "clientsecretbasic":
            self = .clientSecretBasic
        default:
            self = .none
        }
    }
}

/// 键值参数（保持顺序，URL / 表单编码结果可预期）。
public struct OAuth2Parameter: Codable, Equatable, Hashable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// OAuth2 授权码 + PKCE 的配置（存在 vault 密文里；含可选 client_secret）。
public struct OAuth2Configuration: Codable, Equatable, Hashable, Sendable {
    /// 默认 redirect URI：自定义 scheme（给 `ASWebAuthenticationSession` 拦截回调）。
    public static let defaultRedirectURI = "trequest://oauth/callback"

    public var authorizationEndpoint: String
    public var tokenEndpoint: String
    public var clientID: String
    /// 可选客户端密钥（公开客户端留空）。存在 vault 密文里，不进项目文件。
    public var clientSecret: String?
    public var redirectURI: String
    public var scopes: [String]
    /// 授权 URL 上额外带的参数（例如 `prompt=consent`、`access_type=offline`）。
    public var extraAuthParams: [OAuth2Parameter]
    /// token 请求额外带的参数（例如 `audience=…`）。
    public var extraTokenParams: [OAuth2Parameter]
    public var audience: String?
    public var resource: String?
    public var clientAuthentication: OAuth2ClientAuthentication

    public init(
        authorizationEndpoint: String = "",
        tokenEndpoint: String = "",
        clientID: String = "",
        clientSecret: String? = nil,
        redirectURI: String = OAuth2Configuration.defaultRedirectURI,
        scopes: [String] = [],
        extraAuthParams: [OAuth2Parameter] = [],
        extraTokenParams: [OAuth2Parameter] = [],
        audience: String? = nil,
        resource: String? = nil,
        clientAuthentication: OAuth2ClientAuthentication = .clientSecretPost
    ) {
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.redirectURI = redirectURI
        self.scopes = scopes
        self.extraAuthParams = extraAuthParams
        self.extraTokenParams = extraTokenParams
        self.audience = audience
        self.resource = resource
        self.clientAuthentication = clientAuthentication
    }

    enum CodingKeys: String, CodingKey {
        case authorizationEndpoint, tokenEndpoint, clientID, clientSecret, redirectURI, scopes
        case extraAuthParams, extraTokenParams, audience, resource, clientAuthentication
    }

    /// 容忍解码：缺字段给默认值。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.authorizationEndpoint = (try? container.decodeIfPresent(String.self, forKey: .authorizationEndpoint)) ?? ""
        self.tokenEndpoint = (try? container.decodeIfPresent(String.self, forKey: .tokenEndpoint)) ?? ""
        self.clientID = (try? container.decodeIfPresent(String.self, forKey: .clientID)) ?? ""
        self.clientSecret = try? container.decodeIfPresent(String.self, forKey: .clientSecret)
        let redirect = (try? container.decodeIfPresent(String.self, forKey: .redirectURI)) ?? ""
        self.redirectURI = redirect.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Self.defaultRedirectURI : redirect
        self.scopes = ((try? container.decodeIfPresent([String].self, forKey: .scopes)) ?? [])
        self.extraAuthParams = (try? container.decodeIfPresent([OAuth2Parameter].self, forKey: .extraAuthParams)) ?? []
        self.extraTokenParams = (try? container.decodeIfPresent([OAuth2Parameter].self, forKey: .extraTokenParams)) ?? []
        self.audience = try? container.decodeIfPresent(String.self, forKey: .audience)
        self.resource = try? container.decodeIfPresent(String.self, forKey: .resource)
        self.clientAuthentication = (try? container.decodeIfPresent(OAuth2ClientAuthentication.self, forKey: .clientAuthentication)) ?? .clientSecretPost
    }

    /// 去掉首尾空白的 `clientSecret`（空串按 nil）。
    public var trimmedClientSecret: String? {
        guard let trimmed = clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// 实际生效的客户端认证方式：没填 secret 时一律按公开客户端（`.none`）。
    public var effectiveClientAuthentication: OAuth2ClientAuthentication {
        trimmedClientSecret == nil ? .none : clientAuthentication
    }

    /// 配置校验：通过返回 nil，不通过返回中文原因。
    public var validationError: String? {
        if let issue = Self.endpointError(authorizationEndpoint, label: "授权端点") { return issue }
        if let issue = Self.endpointError(tokenEndpoint, label: "Token 端点") { return issue }
        if clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Client ID 不能为空"
        }
        let redirect = redirectURI.trimmingCharacters(in: .whitespacesAndNewlines)
        if redirect.isEmpty {
            return "Redirect URI 不能为空"
        }
        guard let components = URLComponents(string: redirect), let scheme = components.scheme, !scheme.isEmpty else {
            return "Redirect URI 不是合法地址"
        }
        for parameter in extraAuthParams where parameter.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "额外授权参数里有空参数名"
        }
        for parameter in extraTokenParams where parameter.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "额外 Token 参数里有空参数名"
        }
        return nil
    }

    static func endpointError(_ raw: String, label: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "\(label)不能为空" }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              HTTPURLPolicy.isAllowedScheme(scheme),
              let host = components.host, !host.isEmpty else {
            return "\(label)必须是 http/https 地址"
        }
        return nil
    }
}

/// OAuth2 令牌（存在 vault 密文里；`expiresAt == nil` = 不过期 / 未知）。
public struct OAuth2Token: Codable, Equatable, Hashable, Sendable {
    public var accessToken: String
    public var tokenType: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var scope: String?
    public var updatedAt: Date

    public init(
        accessToken: String,
        tokenType: String = "Bearer",
        refreshToken: String? = nil,
        expiresAt: Date? = nil,
        scope: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.accessToken = accessToken
        self.tokenType = tokenType
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
        self.updatedAt = updatedAt
    }

    enum CodingKeys: String, CodingKey {
        case accessToken, tokenType, refreshToken, expiresAt, scope, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.accessToken = (try? container.decodeIfPresent(String.self, forKey: .accessToken)) ?? ""
        let type = (try? container.decodeIfPresent(String.self, forKey: .tokenType)) ?? ""
        self.tokenType = type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Bearer" : type
        self.refreshToken = try? container.decodeIfPresent(String.self, forKey: .refreshToken)
        self.expiresAt = try? container.decodeIfPresent(Date.self, forKey: .expiresAt)
        self.scope = try? container.decodeIfPresent(String.self, forKey: .scope)
        self.updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? Date(timeIntervalSince1970: 0)
    }

    /// 归一化后的 token_type（空 → `Bearer`）。
    public var resolvedTokenType: String {
        let trimmed = tokenType.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Bearer" : trimmed
    }

    /// `Authorization` 头的值：`Bearer <access_token>`。
    public var authorizationHeaderValue: String {
        "\(resolvedTokenType) \(accessToken)"
    }

    /// 是否已过期（到期前 `leeway` 秒也算过期，提前刷新）。
    public func isExpired(now: Date, leeway: TimeInterval = CredentialTokenFreshness.defaultLeeway) -> Bool {
        CredentialTokenFreshness.isExpired(expiresAt: expiresAt, now: now, leeway: leeway)
    }
}

/// OAuth2 凭证在 vault 密文里存的内容（配置 + 当前令牌）。
public struct OAuth2StoredState: Codable, Equatable, Hashable, Sendable {
    public var configuration: OAuth2Configuration
    public var token: OAuth2Token?

    public init(configuration: OAuth2Configuration = OAuth2Configuration(), token: OAuth2Token? = nil) {
        self.configuration = configuration
        self.token = token
    }
}

/// 令牌是否过期 / 快到期的统一判断（`expiresAt == nil` 视为不过期）。
public enum CredentialTokenFreshness {
    /// 默认提前刷新窗口：到期前 60 秒就算过期（避免请求路上过期）。
    public static let defaultLeeway: TimeInterval = 60

    public static func isExpired(expiresAt: Date?, now: Date, leeway: TimeInterval = defaultLeeway) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSince(now) <= leeway
    }
}

/// OAuth2 错误（文案绝不包含 access_token / refresh_token / client_secret / 原始响应体）。
public enum OAuth2Error: Error, LocalizedError, Equatable, Sendable {
    case invalidConfiguration(String)
    case invalidAuthorizationEndpoint
    case tokenRequestFailed(statusCode: Int, error: String?, errorDescription: String?)
    case invalidTokenResponse(String)
    case authorizationDenied(error: String?, errorDescription: String?)
    case stateMismatch
    case missingAuthorizationCode
    case loopbackBindFailed(String)
    case timedOut
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            return "OAuth2 配置有误：\(message)"
        case .invalidAuthorizationEndpoint:
            return "OAuth2 授权端点不是合法地址"
        case .tokenRequestFailed(let statusCode, let error, let description):
            var text = "OAuth2 Token 请求失败（HTTP \(statusCode)）"
            if let error, !error.isEmpty { text += "：\(error)" }
            if let description, !description.isEmpty { text += "（\(description)）" }
            return text
        case .invalidTokenResponse(let reason):
            return "OAuth2 Token 响应无法解析：\(reason)"
        case .authorizationDenied(let error, let description):
            var text = "OAuth2 授权被拒绝"
            if let error, !error.isEmpty { text += "：\(error)" }
            if let description, !description.isEmpty { text += "（\(description)）" }
            return text
        case .stateMismatch:
            return "OAuth2 回调 state 校验失败（可能不是本次授权发起的回调）"
        case .missingAuthorizationCode:
            return "OAuth2 回调里没有 code"
        case .loopbackBindFailed(let detail):
            return "无法在本机回环地址启动 OAuth2 回调服务：\(detail)"
        case .timedOut:
            return "等待 OAuth2 授权回调超时"
        case .cancelled:
            return "已取消 OAuth2 授权"
        }
    }
}

/// 回调 URL 解析（支持自定义 scheme `trequest://oauth/callback?...` 与 loopback `http://127.0.0.1:<port>/callback?...`）。
public enum OAuth2Callback {
    /// 从回调 URL 里取 `code`，并校验 `state`；`error` 参数存在时抛 `authorizationDenied`。
    public static func parse(callbackURL: URL, expectedState: String) throws -> String {
        guard let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw OAuth2Error.missingAuthorizationCode
        }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value
        }
        if let error = value("error"), !error.isEmpty {
            throw OAuth2Error.authorizationDenied(
                error: error,
                errorDescription: truncated(value("error_description"))
            )
        }
        if !expectedState.isEmpty {
            guard let state = value("state"), state == expectedState else {
                throw OAuth2Error.stateMismatch
            }
        }
        guard let code = value("code"), !code.isEmpty else {
            throw OAuth2Error.missingAuthorizationCode
        }
        return code
    }

    /// 错误描述截断（避免把超长响应塞进提示）。
    static func truncated(_ raw: String?, limit: Int = 300) -> String? {
        guard let raw else { return nil }
        let flattened = raw.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        if flattened.count <= limit { return flattened }
        return String(flattened.prefix(limit)) + "…"
    }
}

/// 回调地址的形态判断（自定义 scheme 给 `ASWebAuthenticationSession` 拦截；loopback http 用 `OAuth2LoopbackServer`）。
public enum OAuth2Redirect {
    /// 非 http/https 的 redirect URI 的 scheme（小写，给 `ASWebAuthenticationSession(callbackURLScheme:)`）；loopback http 返回 nil。
    public static func callbackScheme(for redirectURI: String) -> String? {
        guard let url = URL(string: redirectURI.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), !scheme.isEmpty else { return nil }
        if scheme == "http" || scheme == "https" { return nil }
        return scheme
    }

    /// 是否是 loopback http 回调（`http://127.0.0.1:<port>/…` 等）。
    public static func isLoopbackHTTPRedirect(_ redirectURI: String) -> Bool {
        guard let url = URL(string: redirectURI.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return LoopbackEndpointPolicy.isAllowed(url)
    }
}
