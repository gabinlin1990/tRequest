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
public final class CredentialCache: CredentialProviding, @unchecked Sendable {
    private let base: CredentialProviding
    private var hits: [String: StoredCredential] = [:]
    private var misses: Set<String> = []
    private var lookups = 0
    private let lock = NSLock()

    public init(_ base: CredentialProviding) {
        self.base = base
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

    /// 底层 `credential(id:)` 被真正调用了多少次（每个 id 最多一次；诊断 / 单测用）。
    public var underlyingLookupCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return lookups
    }
}
