import Foundation

/// 一次发送内的凭证解密缓存（`docs/MEMORY.md` §3.2 N3：同一个 id 一次发送里只解一次，发送完即丢）。
///
/// `CredentialVault.credential(id:)` 每次都整份读 vault 文件 + JSON 解码 + AES-GCM 解密；
/// 一个请求里同一个凭证被 `Authorization: Bearer {{cred:sso}}`、`{{cred:sso}}` 再来一次、`request.auth`
/// 三处引用时不该解三遍。用法：发送开始时 `let credentials = CredentialCache(vault)`，把它同时交给
/// `RequestExecution.prepare` / `RequestPreparer` / 脚本桥接；缓存只活在这一个 `CredentialCache`
/// 实例里（不落盘、不进 `@Published`、不解密第二次），发送结束随实例一起释放。
///
/// 语义与底层一致：查不到 / 解不开也缓存「没有」（`nil`），同一次发送里不会反复读盘。
///
/// OAuth2 / 自定义 HTTP 令牌刷新：带 `tokenService` 构造时，发送前（异步）调一次
/// `refreshTokens(for:)` 把用到的凭证提前刷新好；刷新失败（或没有可用 token）的 id 记进
/// `failedRefreshIDs`，随后同步的 `credential(id:)` 对它返回 nil → `AuthInjector` / 占位符记未解析凭证。
public final class CredentialCache: CredentialProviding, @unchecked Sendable {
    private let base: CredentialProviding
    private let tokenService: CredentialTokenRefreshing?
    private var hits: [String: StoredCredential] = [:]
    private var misses: Set<String> = []
    private var failedRefreshIDs: Set<String> = []
    private var lookups = 0
    private let lock = NSLock()

    public init(_ base: CredentialProviding, tokenService: CredentialTokenRefreshing? = nil) {
        self.base = base
        self.tokenService = tokenService
    }

    /// `base` 已经是 `CredentialCache` 时原样复用（一次发送里脚本 / 占位符 / 认证注入共用同一个缓存）。
    public static func wrapping(_ base: CredentialProviding?) -> CredentialProviding? {
        guard let base else { return nil }
        if let existing = base as? CredentialCache { return existing }
        return CredentialCache(base)
    }

    public func credential(id: String) -> StoredCredential? {
        lock.lock()
        defer { lock.unlock() }
        if failedRefreshIDs.contains(id) { return nil }
        if let cached = hits[id] { return cached }
        if misses.contains(id) { return nil }
        lookups += 1
        guard let credential = base.credential(id: id) else {
            misses.insert(id)
            return nil
        }
        hits[id] = credential
        return credential
    }

    /// 同步加锁辅助（避免在 async 函数里直接调用 NSLock）。
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// 发送前异步刷新：对给定 id 里 OAuth2 / 自定义 HTTP 的凭证调 `tokenService.ensureFresh`（single-flight）。
    /// 成功 → 直接写进本次发送缓存（后续同步 `credential(id:)` 拿到新 token）；
    /// 失败 / 没有可用 token → 记进失败集合，`credential(id:)` 返回 nil（注入时记未解析）。
    /// 非 OAuth2 / 自定义 HTTP 的凭证不受影响（不进失败集合，也不需要刷新）。
    public func refreshTokens(for credentialIDs: [String]) async {
        guard let tokenService else { return }
        var seen = Set<String>()
        for id in credentialIDs where seen.insert(id).inserted {
            let existing: StoredCredential? = withLock {
                if let hit = hits[id] { return hit }
                if misses.contains(id) { return nil }
                lookups += 1
                guard let loaded = base.credential(id: id) else {
                    misses.insert(id)
                    return nil
                }
                hits[id] = loaded
                return loaded
            }
            guard let existing else { continue }
            guard existing.kind == .oauth2 || existing.kind == .customHTTP else { continue }
            if let updated = await tokenService.ensureFresh(credentialID: id) {
                withLock {
                    hits[id] = updated
                    misses.remove(id)
                    failedRefreshIDs.remove(id)
                }
            } else {
                withLock {
                    failedRefreshIDs.insert(id)
                    hits.removeValue(forKey: id)
                }
            }
        }
    }

    /// 401 重试用：强制刷新一个凭证（不管是否过期）；失败标记未解析。
    public func forceRefresh(credentialID id: String) async -> Bool {
        guard let tokenService else { return false }
        let existing: StoredCredential? = withLock { hits[id] ?? base.credential(id: id) }
        guard let existing else { return false }
        if let updated = await tokenService.refresh(credential: existing) {
            withLock {
                hits[id] = updated
                misses.remove(id)
                failedRefreshIDs.remove(id)
            }
            return true
        } else {
            withLock {
                failedRefreshIDs.insert(id)
                hits.removeValue(forKey: id)
            }
            return false
        }
    }

    /// 底层 `credential(id:)` 被真正调用了多少次（每个 id 最多一次；诊断 / 单测用）。
    public var underlyingLookupCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return lookups
    }
}
