import Foundation

/// 可以读写凭证的存储（`CredentialVault`；单测用内存实现）。
public protocol CredentialStoreUpdating: CredentialProviding {
    func save(_ credential: StoredCredential) throws
}

extension CredentialVault: CredentialStoreUpdating {}

/// 令牌刷新能力的抽象（`CredentialTokenService` 实现；单测可注入假实现）。
public protocol CredentialTokenRefreshing: Sendable {
    /// 取凭证；OAuth2 / 自定义 HTTP 凭证令牌过期（提前 60 秒算过期）或缺失且有 refresh_token / 配置时刷新并写回。
    /// 刷新失败 / 没有可用的刷新方式返回 nil。
    func ensureFresh(credentialID: String) async -> StoredCredential?
    /// 强制刷新（401 重试用）：不管是否过期都请求一次新的 token。
    func refresh(credential: StoredCredential) async -> StoredCredential?
}

/// OAuth2 / 自定义 HTTP 凭证的令牌刷新服务（actor：并发去重 single-flight）。
///
/// - 同一个凭证 id 同时多个调用方触发刷新 → 只发一次网络请求，其余等同一个结果；
/// - 刷新成功 → 写回 `store`（vault 密文）并返回更新后的凭证；
/// - 刷新失败 → 返回 nil，最近一次错误记在 `lastError(for:)`（不含 token / secret / 响应体）；
/// - OAuth2：过期前 60 秒（`leeway`）提前刷新；没有 refresh_token 且令牌已过期 → nil；
/// - 自定义 HTTP：缓存的 token 过期或缺失 → 重新请求本地端点（5 秒超时、1 MB 上限、只 loopback）。
public actor CredentialTokenService: CredentialTokenRefreshing {
    public let store: CredentialStoreUpdating
    public let leeway: TimeInterval
    private let oauth2Client: OAuth2Client
    private let customFetcher: CustomHTTPCredentialFetcher
    private let clock: @Sendable () -> Date

    private var inFlight: [String: Task<StoredCredential?, Never>] = [:]
    private var errors: [String: String] = [:]

    public init(
        store: CredentialStoreUpdating,
        transport: @escaping CredentialHTTPTransport = CredentialHTTP.urlSessionTransport(timeout: 15),
        clock: @escaping @Sendable () -> Date = { Date() },
        leeway: TimeInterval = CredentialTokenFreshness.defaultLeeway,
        customMaxResponseBytes: Int = CustomHTTPCredentialFetcher.defaultMaxResponseBytes,
        customTimeout: TimeInterval = CustomHTTPCredentialFetcher.defaultTimeout
    ) {
        self.store = store
        self.leeway = leeway
        self.clock = clock
        self.oauth2Client = OAuth2Client(transport: transport, clock: clock)
        self.customFetcher = CustomHTTPCredentialFetcher(
            transport: transport,
            clock: clock,
            maxResponseBytes: customMaxResponseBytes,
            timeout: customTimeout
        )
    }

    /// 最近一次刷新失败的原因（成功 / 不需要刷新时清除）；文案不含敏感值。
    public func lastError(for credentialID: String) -> String? {
        errors[credentialID]
    }

    public func ensureFresh(credentialID: String) async -> StoredCredential? {
        await coalesced(credentialID: credentialID) { [self] in
            guard let credential = self.store.credential(id: credentialID) else { return nil }
            return await self.performRefresh(credential, force: false)
        }
    }

    public func refresh(credential: StoredCredential) async -> StoredCredential? {
        await coalesced(credentialID: credential.id) { [self] in
            let current = self.store.credential(id: credential.id) ?? credential
            return await self.performRefresh(current, force: true)
        }
    }

    // MARK: - 内部

    /// 单飞：同一个 id 的并发刷新共用一个任务。
    private func coalesced(
        credentialID: String,
        operation: @escaping @Sendable () async -> StoredCredential?
    ) async -> StoredCredential? {
        if let existing = inFlight[credentialID] {
            return await existing.value
        }
        let task = Task<StoredCredential?, Never> { await operation() }
        inFlight[credentialID] = task
        let result = await task.value
        inFlight[credentialID] = nil
        return result
    }

    private func performRefresh(_ credential: StoredCredential, force: Bool) async -> StoredCredential? {
        let now = clock()
        switch credential.kind {
        case .oauth2:
            guard case .oauth2(var state) = credential.secret else {
                errors[credential.id] = "凭证内容和类型对不上（OAuth2）"
                return nil
            }
            if !force, let token = state.token, !token.accessToken.isEmpty,
               !CredentialTokenFreshness.isExpired(expiresAt: token.expiresAt, now: now, leeway: leeway) {
                errors[credential.id] = nil
                return credential
            }
            guard let refreshToken = state.token?.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !refreshToken.isEmpty else {
                errors[credential.id] = "OAuth2 令牌已过期或尚未授权，且没有 refresh_token"
                return nil
            }
            do {
                let refreshed = try await oauth2Client.refresh(
                    configuration: state.configuration,
                    refreshToken: refreshToken,
                    previousToken: state.token
                )
                state.token = refreshed
                var updated = credential
                updated.secret = .oauth2(state)
                updated.updatedAt = now
                do {
                    try store.save(updated)
                } catch {
                    errors[credential.id] = "令牌已刷新，但写回凭证仓库失败：\(describe(error))"
                    return nil
                }
                errors[credential.id] = nil
                return updated
            } catch {
                errors[credential.id] = describe(error)
                return nil
            }
        case .customHTTP:
            guard case .customHTTP(var state) = credential.secret else {
                errors[credential.id] = "凭证内容和类型对不上（自定义 HTTP）"
                return nil
            }
            if !force, let cached = state.cachedToken, !cached.accessToken.isEmpty,
               !CredentialTokenFreshness.isExpired(expiresAt: cached.expiresAt, now: now, leeway: leeway) {
                errors[credential.id] = nil
                return credential
            }
            do {
                let token = try await customFetcher.fetchToken(configuration: state.configuration, now: now)
                state.cachedToken = token
                var updated = credential
                updated.secret = .customHTTP(state)
                updated.updatedAt = now
                do {
                    try store.save(updated)
                } catch {
                    errors[credential.id] = "token 已获取，但写回凭证仓库失败：\(describe(error))"
                    return nil
                }
                errors[credential.id] = nil
                return updated
            } catch {
                errors[credential.id] = describe(error)
                return nil
            }
        case .basic, .bearer, .apiKey:
            errors[credential.id] = nil
            return credential
        }
    }

    private func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return error.localizedDescription
    }
}

/// 从请求里收集会用到的凭证 id（`request.auth` + 所有 `{{cred:<id>}}` 占位符，按出现顺序去重）。
///
/// 发送前用它把需要刷新的 OAuth2 / 自定义 HTTP 凭证先刷新好（`CredentialCache.refreshTokens(for:)`），
/// 之后同步的 `RequestPreparer.prepare` 就能拿到新鲜 token。
public enum CredentialReferenceScanner {
    public static func credentialIDs(in request: APIRequest) -> [String] {
        var texts: [String] = [request.url]
        for item in request.queryItems where item.isUsable {
            texts.append(item.key)
            texts.append(item.value)
        }
        for item in request.headers where item.isUsable {
            texts.append(item.key)
            texts.append(item.value)
        }
        switch request.body {
        case .none, .binary, .binaryFile:
            break
        case .raw(let text, _):
            texts.append(text)
        case .formUrlEncoded(let items):
            for item in items where item.isUsable {
                texts.append(item.key)
                texts.append(item.value)
            }
        case .multipart(let parts):
            for part in parts {
                switch part {
                case .text(let name, let value):
                    texts.append(name)
                    texts.append(value)
                case .file(let name, let path, _):
                    texts.append(name)
                    texts.append(path)
                }
            }
        }
        return credentialIDs(inTexts: texts, auth: request.auth)
    }

    public static func credentialIDs(inTexts texts: [String], auth: APIAuthRef = .none) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        func append(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
            ordered.append(trimmed)
        }
        if let id = auth.credentialID { append(id) }
        for text in texts {
            merge(credentialIDs(inText: text), into: &ordered, seen: &seen)
        }
        return ordered
    }

    private static func credentialIDs(inText text: String) -> [String] {
        guard text.contains("{{") else { return [] }
        var result: [String] = []
        var rest = text[...]
        while let open = rest.range(of: "{{") {
            let afterOpen = rest[open.upperBound...]
            guard let close = afterOpen.range(of: "}}") else { break }
            let name = String(afterOpen[..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if name.hasPrefix(VariableResolver.credentialPrefix) {
                let id = String(name.dropFirst(VariableResolver.credentialPrefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !id.isEmpty { result.append(id) }
            }
            rest = afterOpen[close.upperBound...]
        }
        return result
    }

    private static func merge(_ ids: [String], into ordered: inout [String], seen: inout Set<String>) {
        for raw in ids {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            ordered.append(trimmed)
        }
    }
}

/// 401 → 刷新凭证并重试一次的决策（纯逻辑，可测）。
///
/// 规则：只有 HTTP 401、尚未重试过、并且本次请求用到的凭证里至少有一个是 OAuth2 / 自定义 HTTP 类型时才重试；
/// 返回需要强制刷新的凭证 id 列表（空 = 不重试）。
public enum CredentialAuthRetry {
    public static func refreshCandidateIDs(
        statusCode: Int,
        alreadyRetried: Bool,
        request: APIRequest,
        credentialKinds: [String: CredentialKind]
    ) -> [String] {
        guard statusCode == 401, !alreadyRetried else { return [] }
        let ids = CredentialReferenceScanner.credentialIDs(in: request)
        return ids.filter { id in
            guard let kind = credentialKinds[id] else { return false }
            return kind == .oauth2 || kind == .customHTTP
        }
    }
}
