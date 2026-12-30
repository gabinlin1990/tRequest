import Foundation

/// 认证注入：按 `APIAuthRef` 从凭证仓库取凭证，产出要加的请求头 / query 参数。
///
/// 注入规则：
/// - **Basic** → `Authorization: Basic base64(username:password)`（UTF-8）；
/// - **Bearer** → `Authorization: Bearer <token>`；
/// - **API Key** → `queryParamName` 非空时加 query 参数 `name=<key>`，否则加请求头
///   `headerName ?? "X-API-Key"`: `<key>`；
/// - **冲突策略：显式优先**——请求里（解析变量后）已经手写了同名请求头（不区分大小写）
///   或同名 query 参数时，不覆盖、不重复加，只记一条 `notes` 说明；
/// - 凭证不存在 / 解不开（`credentials == nil` 或返回 nil）→ 记进 `unresolvedCredentials`，
///   什么都不加（不阻塞发送，由界面提示「未解析凭证」）；
/// - **OAuth2** → `Authorization: <token_type> <access_token>`（默认 Bearer；令牌缺失 / 已过期记未解析）；
/// - **自定义 HTTP** → `<headerName ?? "Authorization">: <tokenType> <token>`（默认 `Bearer`）+ 抓取时映射的额外请求头
///   （同样遵守手写优先）；token 缺失 / 已过期记未解析。
public enum AuthInjector {
    /// API Key 没填请求头名时的默认头。
    public static let defaultAPIKeyHeaderName = "X-API-Key"

    public struct Outcome: Equatable, Sendable {
        public var headers: [HeaderField]
        public var queryItems: [URLQueryItem]
        /// 没解析出来的凭证引用 ID（凭证缺失 / 解不开 / 类型还不支持）。
        public var unresolvedCredentials: [String]
        /// 给用户看的说明（例如：手写请求头覆盖了认证注入）。
        public var notes: [String]

        public init(
            headers: [HeaderField] = [],
            queryItems: [URLQueryItem] = [],
            unresolvedCredentials: [String] = [],
            notes: [String] = []
        ) {
            self.headers = headers
            self.queryItems = queryItems
            self.unresolvedCredentials = unresolvedCredentials
            self.notes = notes
        }
    }

    /// 把认证注入到已解析的请求头 / query 参数上（返回新的数组，不改入参）。
    public static func inject(
        auth: APIAuthRef,
        headers: [HeaderField] = [],
        queryItems: [URLQueryItem] = [],
        credentials: CredentialProviding? = nil,
        now: Date = Date()
    ) -> Outcome {
        var outcome = Outcome(headers: headers, queryItems: queryItems)
        guard let rawID = auth.credentialID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty else {
            return outcome
        }
        guard let credential = credentials?.credential(id: rawID) else {
            outcome.unresolvedCredentials = [rawID]
            return outcome
        }
        let displayName = credential.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? rawID
            : credential.name

        func applyHeader(name: String, value: String) {
            if outcome.headers.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                outcome.notes.append("请求里已手写 \(name) 请求头，认证「\(displayName)」未注入（手写优先）")
            } else {
                outcome.headers.append(HeaderField(name: name, value: value))
            }
        }

        switch credential.kind {
        case .basic:
            guard case .basic(let username, let password) = credential.secret else {
                markKindMismatch(credential, rawID: rawID, into: &outcome)
                return outcome
            }
            let token = Data("\(username):\(password)".utf8).base64EncodedString()
            applyHeader(name: "Authorization", value: "Basic \(token)")
        case .bearer:
            guard case .bearer(let token) = credential.secret else {
                markKindMismatch(credential, rawID: rawID, into: &outcome)
                return outcome
            }
            applyHeader(name: "Authorization", value: "Bearer \(token)")
        case .apiKey:
            guard case .apiKey(let key) = credential.secret else {
                markKindMismatch(credential, rawID: rawID, into: &outcome)
                return outcome
            }
            if let queryName = credential.resolvedAPIKeyQueryName {
                if outcome.queryItems.contains(where: { $0.name == queryName }) {
                    outcome.notes.append("请求里已有名为 \(queryName) 的 query 参数，认证「\(displayName)」的 API Key 未注入（显式参数优先）")
                } else {
                    outcome.queryItems.append(URLQueryItem(name: queryName, value: key))
                }
            } else {
                let headerName = credential.resolvedAPIKeyHeaderName
                applyHeader(name: headerName, value: key)
            }
        case .oauth2:
            guard case .oauth2(let state) = credential.secret else {
                markKindMismatch(credential, rawID: rawID, into: &outcome)
                return outcome
            }
            guard let token = state.token, !token.accessToken.isEmpty else {
                outcome.unresolvedCredentials = [rawID]
                outcome.notes.append("凭证「\(displayName)」尚未完成 OAuth2 授权，未注入")
                return outcome
            }
            if token.isExpired(now: now) {
                outcome.unresolvedCredentials = [rawID]
                outcome.notes.append("凭证「\(displayName)」的 OAuth2 令牌已过期，未能刷新，未注入")
                return outcome
            }
            applyHeader(name: "Authorization", value: token.authorizationHeaderValue)
        case .customHTTP:
            guard case .customHTTP(let state) = credential.secret else {
                markKindMismatch(credential, rawID: rawID, into: &outcome)
                return outcome
            }
            guard let cached = state.cachedToken, !cached.accessToken.isEmpty else {
                outcome.unresolvedCredentials = [rawID]
                outcome.notes.append("凭证「\(displayName)」还没有获取到 token，未注入")
                return outcome
            }
            if cached.isExpired(now: now) {
                outcome.unresolvedCredentials = [rawID]
                outcome.notes.append("凭证「\(displayName)」的 token 已过期，未能重新获取，未注入")
                return outcome
            }
            let configuration = state.configuration
            applyHeader(name: configuration.resolvedHeaderName, value: configuration.authorizationHeaderValue(token: cached.accessToken))
            for name in cached.extraHeaders.keys.sorted() {
                guard let value = cached.extraHeaders[name], !value.isEmpty else { continue }
                applyHeader(name: name, value: value)
            }
        }
        return outcome
    }

    /// 只判「凭证在不在 / 类型能不能注入」，**不解密**（诊断 / 界面实时提示用）。
    ///
    /// 与 `inject(auth:credentials:)` 的 `unresolvedCredentials` 判定一致，区别只在于：
    /// - 不看凭证内容，所以「内容与类型对不上」这种要解密才知道的情况这里不报（发送时 `inject` 会报）；
    /// - 不读 vault、不碰主密钥（`docs/MEMORY.md` §3.2 N3）。
    public static func unresolvedCredentialIDs(
        auth: APIAuthRef,
        presence: CredentialPresenceProviding?
    ) -> [String] {
        guard let rawID = auth.credentialID?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty else {
            return []
        }
        guard let presence else { return [rawID] }
        switch presence.presence(of: rawID) {
        case .missing:
            return [rawID]
        case .present(let kind):
            switch kind {
            case .oauth2, .customHTTP, .basic, .bearer, .apiKey:
                return []
            }
        }
    }

    private static func markKindMismatch(_ credential: StoredCredential, rawID: String, into outcome: inout Outcome) {
        outcome.unresolvedCredentials = [rawID]
        let displayName = credential.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? rawID : credential.name
        outcome.notes.append("凭证「\(displayName)」的内容和类型对不上，未注入")
    }
}

/// `{{cred:<id>}}` 占位符解析：从凭证仓库取凭证，按 `StoredCredential.secretValue` 给出文本值。
///
/// 规则：
/// - Bearer → token；API Key → key；Basic → `base64(username:password)`（写 `Authorization: Basic {{cred:id}}` 正好可用）；
/// - 不是 `cred:` 开头的 key 返回 nil（交回给普通变量解析）；
/// - 凭证缺失 / 解不开返回 nil（解析器会把它记进未解析凭证并原样保留占位符）。
public enum CredentialPlaceholder {
    /// 诊断专用的占位符解析器：只看凭证在不在（不解密）。
    ///
    /// 返回的「值」是空串——`RequestPreparer.diagnose` 只统计 `{{cred:id}}` 有没有解析出来，
    /// 不看解析结果是什么。`presence == nil` 时返回 nil（按「没有凭证来源」处理，全部记未解析）。
    public static func makePresenceProvider(presence: CredentialPresenceProviding?) -> VariableResolver.PlaceholderProvider? {
        guard let presence else { return nil }
        return { key in
            guard key.hasPrefix(VariableResolver.credentialPrefix) else { return nil }
            let id = String(key.dropFirst(VariableResolver.credentialPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, presence.presence(of: id).exists else { return nil }
            return ""
        }
    }

    /// 造一个给 `VariableResolver.extraProvider` 用的占位符解析器；`credentials == nil` 时返回 nil。
    public static func makeProvider(credentials: CredentialProviding?) -> VariableResolver.PlaceholderProvider? {
        guard let credentials else { return nil }
        return { key in
            guard key.hasPrefix(VariableResolver.credentialPrefix) else { return nil }
            let id = String(key.dropFirst(VariableResolver.credentialPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, let credential = credentials.credential(id: id) else { return nil }
            return credential.placeholderValue
        }
    }
}
