import XCTest
@testable import TRequestCore

/// 可计数的凭证来源（spy）：记录每个 id 被真正取了几次（= 解密 / 读 vault 的次数）。
final class CountingCredentialProvider: CredentialProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private let table: [String: StoredCredential]

    init(_ credentials: [StoredCredential]) {
        var table: [String: StoredCredential] = [:]
        for credential in credentials { table[credential.id] = credential }
        self.table = table
    }

    func credential(id: String) -> StoredCredential? {
        lock.lock()
        defer { lock.unlock() }
        counts[id, default: 0] += 1
        return table[id]
    }

    /// 底层被调用的总次数。
    var totalLookups: Int {
        lock.lock()
        defer { lock.unlock() }
        return counts.values.reduce(0, +)
    }

    func lookups(of id: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[id] ?? 0
    }
}

/// 一次发送内的凭证解密缓存（Q11 / N3）：
/// 同一个 id 一次发送只向底层取一次（命中缓存 / 缓存「没有」），跨 id 互不影响，线程安全，用完即丢。
final class CredentialCacheTests: XCTestCase {

    private func bearer(id: String = "sso", token: String = "tok-1") -> StoredCredential {
        StoredCredential(id: id, name: "SSO", kind: .bearer, secret: .bearer(token: token))
    }

    func testCachesHitsAndMissesPerID() {
        let spy = CountingCredentialProvider([bearer()])
        let cache = CredentialCache(spy)

        XCTAssertEqual(cache.credential(id: "sso")?.secretValue, "tok-1")
        XCTAssertEqual(cache.credential(id: "sso")?.secretValue, "tok-1")
        XCTAssertEqual(cache.credential(id: "sso")?.secretValue, "tok-1")
        XCTAssertEqual(spy.lookups(of: "sso"), 1, "同一个 id 只向底层取一次")
        XCTAssertEqual(cache.underlyingLookupCount, 1)

        // 查不到也缓存（同一次发送里不反复读盘）
        XCTAssertNil(cache.credential(id: "missing"))
        XCTAssertNil(cache.credential(id: "missing"))
        XCTAssertEqual(spy.lookups(of: "missing"), 1)
        XCTAssertEqual(cache.underlyingLookupCount, 2)

        // 不同 id 各取一次
        _ = cache.credential(id: "other")
        XCTAssertEqual(cache.underlyingLookupCount, 3)
    }

    func testWrappingWrapsOnceAndReusesExistingCache() throws {
        let spy = CountingCredentialProvider([bearer()])
        let first = try XCTUnwrap(CredentialCache.wrapping(spy) as? CredentialCache)
        // 已经是缓存：原样复用（不会再包一层，第二次包装后还是同一个实例）
        let second = try XCTUnwrap(CredentialCache.wrapping(first) as? CredentialCache)
        XCTAssertTrue(second === first)
        XCTAssertNil(CredentialCache.wrapping(nil))
        // 包装后的实例仍然只向底层取一次
        _ = first.credential(id: "sso")
        _ = first.credential(id: "sso")
        XCTAssertEqual(spy.lookups(of: "sso"), 1)
    }

    func testConcurrentLookupsHitUnderlyingOnlyOnce() {
        let spy = CountingCredentialProvider([bearer()])
        let cache = CredentialCache(spy)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "credential-cache-test", attributes: .concurrent)
        let results = NSMutableArray()
        let resultsLock = NSLock()
        for _ in 0..<32 {
            queue.async(group: group) {
                let value = cache.credential(id: "sso")?.secretValue
                resultsLock.lock()
                results.add(value ?? "nil")
                resultsLock.unlock()
            }
        }
        group.wait()
        XCTAssertEqual(results.count, 32)
        XCTAssertEqual(Set(results.compactMap { $0 as? String }), ["tok-1"])
        // 查 / 取都在同一把锁里：32 个并发线程也只向底层取 1 次。
        XCTAssertEqual(spy.lookups(of: "sso"), 1)
    }

    func testPrepareDecryptsSharedCredentialOnceAcrossPlaceholderAndAuth() throws {
        let spy = CountingCredentialProvider([bearer(token: "tok-shared")])
        let request = APIRequest(
            name: "共享凭证",
            method: .get,
            url: "https://api.test/me",
            headers: [
                KeyValueItem(key: "X-Copy", value: "{{cred:sso}}"),
                KeyValueItem(key: "X-Copy2", value: "Bearer {{cred:sso}}")
            ],
            auth: .credentialRef("sso")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil, credentials: spy)

        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer tok-shared", "认证注入照常")
        XCTAssertEqual(preparation.headerValue(for: "X-Copy"), "tok-shared")
        XCTAssertEqual(preparation.headerValue(for: "X-Copy2"), "Bearer tok-shared")
        XCTAssertTrue(preparation.unresolved.isEmpty)
        XCTAssertEqual(spy.lookups(of: "sso"), 1, "占位符 ×2 + 认证注入，同一 id 只解一次（N3）")
    }

    func testPrepareUsesCallerProvidedCacheAcrossCalls() throws {
        // 调用方（AppModel）自己建缓存交给多次 prepare / 脚本桥接：跨调用也只解一次。
        let spy = CountingCredentialProvider([bearer(token: "tok-outer")])
        let cache = CredentialCache(spy)
        let request = APIRequest(
            name: "跨调用",
            method: .get,
            url: "https://api.test/me",
            headers: [KeyValueItem(key: "X-Copy", value: "{{cred:sso}}")],
            auth: .credentialRef("sso")
        )
        let first = try RequestPreparer.prepare(request, environment: nil, credentials: cache)
        // 模拟脚本桥接用同一个缓存取 secretValue
        let scriptValue = cache.credential(id: "sso")?.secretValue
        let second = try RequestPreparer.prepare(request, environment: nil, credentials: cache)

        XCTAssertEqual(first.headerValue(for: "Authorization"), "Bearer tok-outer")
        XCTAssertEqual(second.headerValue(for: "Authorization"), "Bearer tok-outer")
        XCTAssertEqual(scriptValue, "tok-outer")
        XCTAssertEqual(spy.lookups(of: "sso"), 1, "同一个 CredentialCache 跨 prepare / 脚本桥接只解一次")
    }

    // MARK: - 诊断（presence）不解密

    func testDiagnoseWithPresenceDoesNotTouchCredentialLookup() {
        let spy = CountingCredentialProvider([bearer()])
        let presence = CredentialPresenceTable([bearer()])
        let request = APIRequest(
            name: "诊断",
            method: .get,
            url: "https://api.test/me",
            headers: [KeyValueItem(key: "X-Copy", value: "{{cred:sso}}")],
            auth: .credentialRef("sso")
        )
        let diagnosed = RequestPreparer.diagnose(request, environment: nil, presence: presence)
        XCTAssertTrue(diagnosed.isEmpty, "凭证存在 → 没有未解析提示：\(diagnosed)")
        XCTAssertEqual(spy.totalLookups, 0, "presence 诊断不该向 CredentialProviding 要真值（不解密）")
    }

    func testDiagnoseWithPresenceReportsMissingCredentialAndPlaceholder() {
        let presence = CredentialPresenceTable([bearer(id: "present")])
        let request = APIRequest(
            name: "缺凭证",
            method: .get,
            url: "https://api.test/me",
            headers: [KeyValueItem(key: "X-Copy", value: "{{cred:absent}}")],
            auth: .credentialRef("absent")
        )
        let diagnosed = RequestPreparer.diagnose(request, environment: nil, presence: presence)
        XCTAssertEqual(diagnosed.credentials, ["absent"], "占位符与认证引用同名，去重成一个")
        XCTAssertEqual(diagnosed.hint, "未解析凭证：absent")
    }

    func testDiagnoseWithPresenceAcceptsOAuth2AndCustomHTTPKinds() {
        let presence = CredentialPresenceTable(kinds: ["oauth": .oauth2, "custom": .customHTTP])
        let request = APIRequest(name: "OAuth", method: .get, url: "https://api.test/me", auth: .credentialRef("oauth"))
        let diagnosed = RequestPreparer.diagnose(request, environment: nil, presence: presence)
        XCTAssertTrue(diagnosed.isEmpty, "OAuth2 / 自定义 HTTP 现在可注入，只看存在性不报未解析")
        let customRequest = APIRequest(name: "Custom", method: .get, url: "https://api.test/me", auth: .credentialRef("custom"))
        XCTAssertTrue(RequestPreparer.diagnose(customRequest, environment: nil, presence: presence).isEmpty)

        // 占位符只看存在性（类型不影响 {{cred:id}} 有没有值）
        let viaHeader = APIRequest(
            name: "OAuth 占位符",
            method: .get,
            url: "https://api.test/me",
            headers: [KeyValueItem(key: "X-Token", value: "{{cred:oauth}}")]
        )
        XCTAssertTrue(RequestPreparer.diagnose(viaHeader, environment: nil, presence: presence).isEmpty)
    }

    func testDiagnoseWithoutPresenceFallsBackToDecryptingLegacyPath() {
        // 旧调用（只给 credentials:）行为不变：会调 credential(id:) 取真值判断存在性。
        let spy = CountingCredentialProvider([bearer()])
        let request = APIRequest(name: "旧路径", method: .get, url: "https://api.test/me", auth: .credentialRef("sso"))
        let diagnosed = RequestPreparer.diagnose(request, environment: nil, credentials: spy)
        XCTAssertTrue(diagnosed.isEmpty)
        XCTAssertEqual(spy.lookups(of: "sso"), 1, "兼容路径仍走旧逻辑（会解密一次）")
    }
}
