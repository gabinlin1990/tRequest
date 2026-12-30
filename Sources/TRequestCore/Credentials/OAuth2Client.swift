import Foundation

/// OAuth2 授权码 + PKCE 客户端（纯逻辑；网络通过注入的 `CredentialHTTPTransport`）。
///
/// 流程：
/// 1. `OAuth2PKCE.generateCodeVerifier()` → `code_challenge = BASE64URL(SHA256(verifier))`（method S256）；
/// 2. `OAuth2PKCE.generateState()` + `authorizationURL(configuration:pkce:state:redirectURI:)` →
///    用系统 WebView（`ASWebAuthenticationSession`，App 侧 `OAuth2Authorizer`）打开，回调到
///    `redirectURI`（默认自定义 scheme `trequest://oauth/callback`，也可用 loopback `http://127.0.0.1:<port>/callback`）；
/// 3. 从回调 URL 取 `code`（`OAuth2Callback.parse`，校验 `state`）；
/// 4. `exchangeCode(...)` POST `application/x-www-form-urlencoded` 到 token 端点；
/// 5. 过期前 / 401 时 `refresh(...)`（`grant_type=refresh_token`）。
///
/// 错误文案不含 token / client_secret / 原始响应体。
public struct OAuth2Client: Sendable {
    public let transport: CredentialHTTPTransport
    public let clock: @Sendable () -> Date
    /// token 响应体上限（256 KB）。
    public let maxResponseBytes: Int

    public init(
        transport: @escaping CredentialHTTPTransport = CredentialHTTP.urlSessionTransport(timeout: 15),
        clock: @escaping @Sendable () -> Date = { Date() },
        maxResponseBytes: Int = 262_144
    ) {
        self.transport = transport
        self.clock = clock
        self.maxResponseBytes = maxResponseBytes
    }

    // MARK: - 授权 URL

    /// 构造授权 URL（保留授权端点里已有的 query，追加 OAuth2 参数）。
    ///
    /// 参数顺序：`response_type=code`、`client_id`、`redirect_uri`、`scope`（空格分隔）、`state`、
    /// `code_challenge`、`code_challenge_method=S256`、`audience`、`resource`、`extraAuthParams`。
    /// 值按 RFC 3986 unreserved 严格 percent-encode（空格 → `%20`，`+` → `%2B`）。
    public func authorizationURL(
        configuration: OAuth2Configuration,
        pkce: OAuth2PKCE,
        state: String,
        redirectURI: String? = nil
    ) throws -> URL {
        try Self.authorizationURL(
            configuration: configuration,
            codeChallenge: pkce.codeChallenge,
            state: state,
            redirectURI: redirectURI
        )
    }

    public static func authorizationURL(
        configuration: OAuth2Configuration,
        codeChallenge: String,
        state: String,
        redirectURI: String? = nil
    ) throws -> URL {
        let endpoint = configuration.authorizationEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: endpoint),
              let scheme = components.scheme?.lowercased(),
              HTTPURLPolicy.isAllowedScheme(scheme),
              components.host?.isEmpty == false else {
            throw OAuth2Error.invalidAuthorizationEndpoint
        }
        let effectiveRedirect = (redirectURI?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? redirectURI! : configuration.redirectURI)
        var parameters: [OAuth2Parameter] = [
            OAuth2Parameter(name: "response_type", value: "code"),
            OAuth2Parameter(name: "client_id", value: configuration.clientID.trimmingCharacters(in: .whitespacesAndNewlines)),
            OAuth2Parameter(name: "redirect_uri", value: effectiveRedirect)
        ]
        let scope = configuration.scopes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !scope.isEmpty {
            parameters.append(OAuth2Parameter(name: "scope", value: scope.joined(separator: " ")))
        }
        parameters.append(OAuth2Parameter(name: "state", value: state))
        parameters.append(OAuth2Parameter(name: "code_challenge", value: codeChallenge))
        parameters.append(OAuth2Parameter(name: "code_challenge_method", value: OAuth2PKCE.method))
        if let audience = configuration.audience?.trimmingCharacters(in: .whitespacesAndNewlines), !audience.isEmpty {
            parameters.append(OAuth2Parameter(name: "audience", value: audience))
        }
        if let resource = configuration.resource?.trimmingCharacters(in: .whitespacesAndNewlines), !resource.isEmpty {
            parameters.append(OAuth2Parameter(name: "resource", value: resource))
        }
        for parameter in configuration.extraAuthParams {
            let name = parameter.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            parameters.append(OAuth2Parameter(name: name, value: parameter.value))
        }
        let encoded = parameters
            .map { "\(percentEncode($0.name))=\(percentEncode($0.value))" }
            .joined(separator: "&")
        let existing = components.percentEncodedQuery ?? ""
        components.percentEncodedQuery = existing.isEmpty ? encoded : existing + "&" + encoded
        guard let url = components.url else {
            throw OAuth2Error.invalidAuthorizationEndpoint
        }
        return url
    }

    // MARK: - Token 请求构造

    /// 授权码换取 token 的请求（`grant_type=authorization_code`）。
    public static func makeExchangeRequest(
        configuration: OAuth2Configuration,
        code: String,
        codeVerifier: String,
        redirectURI: String? = nil,
        now: Date = Date()
    ) throws -> URLRequest {
        let effectiveRedirect = (redirectURI?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? redirectURI! : configuration.redirectURI)
        var parameters: [OAuth2Parameter] = [
            OAuth2Parameter(name: "grant_type", value: "authorization_code"),
            OAuth2Parameter(name: "code", value: code),
            OAuth2Parameter(name: "redirect_uri", value: effectiveRedirect),
            OAuth2Parameter(name: "code_verifier", value: codeVerifier)
        ]
        return try makeTokenRequest(configuration: configuration, parameters: &parameters)
    }

    /// 刷新 token 的请求（`grant_type=refresh_token`）。
    public static func makeRefreshRequest(
        configuration: OAuth2Configuration,
        refreshToken: String,
        now: Date = Date()
    ) throws -> URLRequest {
        var parameters: [OAuth2Parameter] = [
            OAuth2Parameter(name: "grant_type", value: "refresh_token"),
            OAuth2Parameter(name: "refresh_token", value: refreshToken)
        ]
        return try makeTokenRequest(configuration: configuration, parameters: &parameters)
    }

    private static func makeTokenRequest(
        configuration: OAuth2Configuration,
        parameters: inout [OAuth2Parameter]
    ) throws -> URLRequest {
        let endpoint = configuration.tokenEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: endpoint),
              let scheme = url.scheme?.lowercased(),
              HTTPURLPolicy.isAllowedScheme(scheme),
              url.host?.isEmpty == false else {
            throw OAuth2Error.invalidConfiguration("Token 端点必须是 http/https 地址")
        }
        let clientID = configuration.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = configuration.trimmedClientSecret
        let auth = configuration.effectiveClientAuthentication
        var authorizationHeader: String?
        switch auth {
        case .none:
            parameters.append(OAuth2Parameter(name: "client_id", value: clientID))
        case .clientSecretPost:
            parameters.append(OAuth2Parameter(name: "client_id", value: clientID))
            parameters.append(OAuth2Parameter(name: "client_secret", value: secret ?? ""))
        case .clientSecretBasic:
            // RFC 6749 §2.3.1：id / secret 先按 application/x-www-form-urlencoded 编码再 base64。
            let raw = "\(formEncode(clientID)):\(formEncode(secret ?? ""))"
            authorizationHeader = "Basic " + Data(raw.utf8).base64EncodedString()
        }
        for parameter in configuration.extraTokenParams {
            let name = parameter.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            parameters.append(OAuth2Parameter(name: name, value: parameter.value))
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let authorizationHeader {
            request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = Data(parameters.map { "\(formEncode($0.name))=\(formEncode($0.value))" }.joined(separator: "&").utf8)
        return request
    }

    // MARK: - 执行

    /// 用授权码换 token。
    public func exchangeCode(
        configuration: OAuth2Configuration,
        code: String,
        codeVerifier: String,
        redirectURI: String? = nil
    ) async throws -> OAuth2Token {
        let request = try Self.makeExchangeRequest(
            configuration: configuration,
            code: code,
            codeVerifier: codeVerifier,
            redirectURI: redirectURI
        )
        let now = clock()
        let response = try await send(request)
        return try Self.parseTokenResponse(
            statusCode: response.statusCode,
            body: response.body,
            now: now,
            previousRefreshToken: nil
        )
    }

    /// 用 refresh_token 换新 token；响应里没带新的 refresh_token 时沿用旧值。
    public func refresh(
        configuration: OAuth2Configuration,
        refreshToken: String,
        previousToken: OAuth2Token? = nil
    ) async throws -> OAuth2Token {
        let request = try Self.makeRefreshRequest(configuration: configuration, refreshToken: refreshToken)
        let now = clock()
        let response = try await send(request)
        return try Self.parseTokenResponse(
            statusCode: response.statusCode,
            body: response.body,
            now: now,
            previousRefreshToken: refreshToken
        )
    }

    private func send(_ request: URLRequest) async throws -> CredentialEndpointResponse {
        let response = try await transport(request)
        if response.body.count > maxResponseBytes {
            throw CredentialTransportError.responseTooLarge(limit: maxResponseBytes)
        }
        return response
    }

    // MARK: - 响应解析

    /// 解析 token 端点响应：
    /// - 非 2xx 或响应带 `error` 且没有 `access_token` → 抛 `tokenRequestFailed`（只带 error / error_description，截断 300 字）；
    /// - 2xx → `access_token` 必填；`token_type` 缺省 `Bearer`；`expires_in` 支持数字或数字字符串 → `expiresAt = now + expires_in`；
    ///   `refresh_token` 缺省沿用 `previousRefreshToken`（刷新时）；`scope` 可选。
    public static func parseTokenResponse(
        statusCode: Int,
        body: Data,
        now: Date,
        previousRefreshToken: String? = nil
    ) throws -> OAuth2Token {
        let json = (try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed])) as? [String: Any]
        func string(_ key: String) -> String? {
            guard let value = json?[key] else { return nil }
            if let text = value as? String { return text }
            return nil
        }
        let error = string("error")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let errorDescription = OAuth2Callback.truncated(string("error_description"))
        let statusOK = (200...299).contains(statusCode)
        guard statusOK else {
            throw OAuth2Error.tokenRequestFailed(
                statusCode: statusCode,
                error: error?.isEmpty == false ? error : nil,
                errorDescription: errorDescription
            )
        }
        if let error, !error.isEmpty, string("access_token") == nil {
            throw OAuth2Error.tokenRequestFailed(statusCode: statusCode, error: error, errorDescription: errorDescription)
        }
        guard let json else {
            throw OAuth2Error.invalidTokenResponse("响应不是 JSON 对象")
        }
        guard let accessToken = (json["access_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !accessToken.isEmpty else {
            throw OAuth2Error.invalidTokenResponse("缺少 access_token")
        }
        let rawType = (json["token_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tokenType = rawType.isEmpty ? "Bearer" : rawType

        var expiresAt: Date?
        if let rawExpiresIn = json["expires_in"] {
            let seconds: Double?
            if let number = rawExpiresIn as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                seconds = number.doubleValue
            } else if let text = rawExpiresIn as? String {
                seconds = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                seconds = nil
            }
            if let seconds, seconds.isFinite, seconds >= 0 {
                expiresAt = now.addingTimeInterval(seconds)
            }
        }

        let rawRefresh = (json["refresh_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let refreshToken: String?
        if let rawRefresh, !rawRefresh.isEmpty {
            refreshToken = rawRefresh
        } else {
            refreshToken = previousRefreshToken
        }
        let scope = (json["scope"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return OAuth2Token(
            accessToken: accessToken,
            tokenType: tokenType,
            refreshToken: (refreshToken?.isEmpty == false) ? refreshToken : nil,
            expiresAt: expiresAt,
            scope: (scope?.isEmpty == false) ? scope : nil,
            updatedAt: now
        )
    }

    // MARK: - 编码

    /// RFC 3986 unreserved 之外全部 percent-encode（UTF-8 字节，大写十六进制）。
    public static func percentEncode(_ value: String) -> String {
        var out = ""
        for byte in value.utf8 {
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2D, 0x2E, 0x5F, 0x7E:
                out.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    /// `application/x-www-form-urlencoded` 编码（空格 → `%20`，与 `percentEncode` 同规则）。
    public static func formEncode(_ value: String) -> String {
        percentEncode(value)
    }
}
