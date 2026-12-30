import XCTest
import Security
@testable import TRequestCore

/// `NetworkSettings` 模型 / Codable 容忍 / 代理字典 / 认证挑战决策 / 本机设置存储。
/// 纯逻辑 + UserDefaults suite + 内存 secret store：不连网络、不碰真实 Keychain。
final class NetworkSettingsTests: XCTestCase {

    // MARK: - 默认值 / 兼容性

    func testDefaultSettingsMatchLegacyBehaviour() {
        let settings = NetworkSettings()
        XCTAssertEqual(settings.proxy, .system, "默认跟随系统代理（不设置 connectionProxyDictionary）")
        XCTAssertNil(settings.clientCertificate)
        XCTAssertFalse(settings.allowInsecureTLS, "默认不跳过 TLS 校验")
        XCTAssertTrue(settings.pinnedCertificateSHA256.isEmpty)
        XCTAssertNil(NetworkProxyDictionary.make(for: settings.proxy), "system 不写代理字典")
        XCTAssertEqual(settings.schemaVersion, NetworkSettings.currentSchemaVersion)
    }

    func testCodableRoundTripPreservesNonSecretFields() throws {
        var settings = NetworkSettings()
        settings.proxy = .manual(ManualProxySettings(kind: .socks, host: "proxy.local", port: 1080, username: "alice", password: "pw-1"))
        settings.clientCertificate = ClientCertificateSettings(p12Path: "/tmp/cert.p12", password: "pw-2")
        settings.allowInsecureTLS = true
        settings.pinnedCertificateSHA256 = ["AA:BB"]

        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(NetworkSettings.self, from: data)

        XCTAssertEqual(decoded.proxy.mode, .manual)
        guard case .manual(let manual) = decoded.proxy else { return XCTFail("应是手动代理") }
        XCTAssertEqual(manual.kind, .socks)
        XCTAssertEqual(manual.host, "proxy.local")
        XCTAssertEqual(manual.port, 1080)
        XCTAssertEqual(manual.username, "alice")
        XCTAssertNil(manual.password, "密码不参与 Codable 编码 / 解码")
        XCTAssertEqual(decoded.clientCertificate?.p12Path, "/tmp/cert.p12")
        XCTAssertNil(decoded.clientCertificate?.password, "p12 密码不参与 Codable 编码 / 解码")
        XCTAssertTrue(decoded.allowInsecureTLS)
        XCTAssertEqual(decoded.pinnedCertificateSHA256, ["AA:BB"])
    }

    func testSecretsNeverAppearInEncodedJSON() throws {
        var settings = NetworkSettings()
        settings.proxy = .manual(ManualProxySettings(host: "proxy.local", port: 8080, username: "alice", password: "super-secret-proxy-pw"))
        settings.clientCertificate = ClientCertificateSettings(p12Path: "/tmp/c.p12", password: "super-secret-p12-pw")
        let data = try JSONEncoder().encode(settings)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("super-secret-proxy-pw"), "代理密码不得出现在编码结果里")
        XCTAssertFalse(json.contains("super-secret-p12-pw"), "p12 密码不得出现在编码结果里")
        XCTAssertFalse(json.lowercased().contains("password"), "JSON 里不应有 password 字段")
    }

    func testWithoutSecretsStripsBothPasswords() {
        var settings = NetworkSettings()
        settings.proxy = .manual(ManualProxySettings(host: "h", port: 1, username: "u", password: "p"))
        settings.clientCertificate = ClientCertificateSettings(p12Path: "/x.p12", password: "q")
        let redacted = settings.withoutSecrets
        XCTAssertNil(redacted.proxy.manual?.password)
        XCTAssertNil(redacted.clientCertificate?.password)
        XCTAssertEqual(redacted.proxy.manual?.host, "h", "非敏感字段保留")
        XCTAssertEqual(settings.proxy.manual?.password, "p", "原对象不被改")
    }

    func testDecodeToleratesMissingFields() throws {
        let decoded = try JSONDecoder().decode(NetworkSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded.proxy, .system)
        XCTAssertNil(decoded.clientCertificate)
        XCTAssertFalse(decoded.allowInsecureTLS)
        XCTAssertTrue(decoded.pinnedCertificateSHA256.isEmpty)
    }

    func testDecodeToleratesBadTypesAndUnknownValues() throws {
        let json = """
        {
          "schemaVersion": "not-a-number",
          "proxy": { "mode": "turbo", "kind": 12, "host": 5, "port": "x" },
          "clientCertificate": "nope",
          "allowInsecureTLS": "yes",
          "pinnedCertificateSHA256": "not-an-array"
        }
        """
        let decoded = try JSONDecoder().decode(NetworkSettings.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.proxy, .system, "未知代理模式回退 system")
        XCTAssertNil(decoded.clientCertificate)
        XCTAssertFalse(decoded.allowInsecureTLS)
        XCTAssertTrue(decoded.pinnedCertificateSHA256.isEmpty)
        XCTAssertEqual(decoded.schemaVersion, NetworkSettings.currentSchemaVersion)
    }

    func testDecodeInvalidManualProxyFallsBackToSystem() throws {
        let badHost = """
        { "proxy": { "mode": "manual", "kind": "http", "host": "   ", "port": 8080 } }
        """
        XCTAssertEqual(try JSONDecoder().decode(NetworkSettings.self, from: Data(badHost.utf8)).proxy, .system)

        let badPort = """
        { "proxy": { "mode": "manual", "kind": "http", "host": "proxy.local", "port": 70000 } }
        """
        XCTAssertEqual(try JSONDecoder().decode(NetworkSettings.self, from: Data(badPort.utf8)).proxy, .system)

        let badKind = """
        { "proxy": { "mode": "manual", "kind": "ftp", "host": "proxy.local", "port": 8080, "username": "u" } }
        """
        let decoded = try JSONDecoder().decode(NetworkSettings.self, from: Data(badKind.utf8))
        guard case .manual(let manual) = decoded.proxy else { return XCTFail("host/port 合法，应保留 manual") }
        XCTAssertEqual(manual.kind, .http, "未知代理类型回退 http")
    }

    func testDecodeUnknownVersionStillParsesBestEffort() throws {
        let json = """
        { "schemaVersion": 99, "proxy": { "mode": "manual", "kind": "socks", "host": "h", "port": 1080 }, "allowInsecureTLS": true }
        """
        let decoded = try JSONDecoder().decode(NetworkSettings.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.schemaVersion, 99)
        XCTAssertEqual(decoded.proxy.manual?.kind, .socks)
        XCTAssertTrue(decoded.allowInsecureTLS)
    }

    func testDecodeCertificateWithoutPathBecomesNil() throws {
        let json = """
        { "clientCertificate": { "p12Path": "   " } }
        """
        XCTAssertNil(try JSONDecoder().decode(NetworkSettings.self, from: Data(json.utf8)).clientCertificate)
    }

    // MARK: - 代理字典

    func testProxyDictionarySystemIsNil() {
        XCTAssertNil(NetworkProxyDictionary.make(for: .system))
    }

    func testProxyDictionaryDirectDisablesSystemProxies() {
        let dict = NetworkProxyDictionary.make(for: .direct)
        XCTAssertEqual(dict?["HTTPEnable"] as? Int, 0)
        XCTAssertEqual(dict?["HTTPSEnable"] as? Int, 0)
        XCTAssertEqual(dict?["SOCKSEnable"] as? Int, 0)
        XCTAssertEqual(dict?["ProxyAutoConfigEnable"] as? Int, 0)
        XCTAssertNil(dict?["HTTPProxy"])
    }

    func testProxyDictionaryManualHTTP() {
        let dict = NetworkProxyDictionary.make(for: .manual(ManualProxySettings(kind: .http, host: " proxy.local ", port: 8080)))
        XCTAssertEqual(dict?["HTTPEnable"] as? Int, 1)
        XCTAssertEqual(dict?["HTTPProxy"] as? String, "proxy.local")
        XCTAssertEqual(dict?["HTTPPort"] as? Int, 8080)
        XCTAssertEqual(dict?["HTTPSEnable"] as? Int, 1, "HTTP 代理同时用于 HTTPS（CONNECT）")
        XCTAssertEqual(dict?["HTTPSProxy"] as? String, "proxy.local")
        XCTAssertEqual(dict?["HTTPSPort"] as? Int, 8080)
        XCTAssertEqual(dict?["SOCKSEnable"] as? Int, 0)
    }

    func testProxyDictionaryManualSOCKS() {
        let dict = NetworkProxyDictionary.make(for: .manual(ManualProxySettings(kind: .socks, host: "sock.local", port: 1080)))
        XCTAssertEqual(dict?["SOCKSEnable"] as? Int, 1)
        XCTAssertEqual(dict?["SOCKSProxy"] as? String, "sock.local")
        XCTAssertEqual(dict?["SOCKSPort"] as? Int, 1080)
        XCTAssertEqual(dict?["HTTPEnable"] as? Int, 0)
        XCTAssertEqual(dict?["HTTPSEnable"] as? Int, 0)
    }

    func testProxyDictionaryInvalidManualReturnsNil() {
        XCTAssertNil(NetworkProxyDictionary.make(for: .manual(ManualProxySettings(host: "", port: 8080))))
        XCTAssertNil(NetworkProxyDictionary.make(for: .manual(ManualProxySettings(host: "h", port: 0))))
        XCTAssertNil(NetworkProxyDictionary.make(for: .manual(ManualProxySettings(host: "h", port: 65536))))
    }

    func testMakeSessionConfigurationSystemReturnsSameObjectAndManualCopies() {
        let base = URLSessionConfiguration.ephemeral
        let systemResult = NetworkSettings().makeSessionConfiguration(from: base)
        XCTAssertTrue(systemResult === base, "system 模式原样返回，不改不复制")
        XCTAssertNil(systemResult.connectionProxyDictionary)

        var settings = NetworkSettings()
        settings.proxy = .manual(ManualProxySettings(host: "proxy.local", port: 3128))
        let manualResult = settings.makeSessionConfiguration(from: base)
        XCTAssertFalse(manualResult === base, "手动代理复制一份配置")
        XCTAssertNil(base.connectionProxyDictionary, "不修改调用方传进来的原配置")
        XCTAssertEqual(manualResult.connectionProxyDictionary?["HTTPProxy"] as? String, "proxy.local")
        XCTAssertEqual(manualResult.connectionProxyDictionary?["HTTPPort"] as? Int, 3128)
    }

    // MARK: - 指纹白名单规范化

    func testFingerprintNormalization() {
        XCTAssertEqual(NetworkSettings.normalizeFingerprint("AA:BB:cc 11"), "aabbcc11")
        XCTAssertEqual(NetworkSettings.normalizeFingerprint("0xAABB"), "aabb", "去掉 0x 前缀")
        var settings = NetworkSettings()
        settings.pinnedCertificateSHA256 = ["AA:BB", "aabb", "  ", "CC"]
        XCTAssertEqual(settings.normalizedPinnedFingerprints, ["aabb", "cc"], "去重 + 去空 + 小写")
        XCTAssertTrue(settings.hasInvalidFingerprints, "长度不是 64 位的算无效")
    }

    func testPreemptiveProxyAuthorizationOnlyForPlainHTTPWithUsername() {
        var settings = NetworkSettings()
        settings.proxy = .manual(ManualProxySettings(kind: .http, host: "p", port: 8080, username: "alice", password: "pw"))
        let httpURL = URL(string: "http://example.test/x")!
        let httpsURL = URL(string: "https://example.test/x")!
        let expected = "Basic " + Data("alice:pw".utf8).base64EncodedString()
        XCTAssertEqual(settings.preemptiveProxyAuthorizationHeader(for: httpURL), expected)
        XCTAssertNil(settings.preemptiveProxyAuthorizationHeader(for: httpsURL), "HTTPS 走 CONNECT 挑战，代理凭据不能写进内层请求")
        // 明文 ws://（WebSocket 握手）与 http:// 同理预置；wss:// 走 CONNECT，不预置。
        XCTAssertEqual(settings.preemptiveProxyAuthorizationHeader(for: URL(string: "ws://example.test/chat")!), expected)
        XCTAssertNil(settings.preemptiveProxyAuthorizationHeader(for: URL(string: "wss://example.test/chat")!), "wss 走 CONNECT 挑战")
        settings.proxy = .manual(ManualProxySettings(kind: .socks, host: "p", port: 1080, username: "alice", password: "pw"))
        XCTAssertNil(settings.preemptiveProxyAuthorizationHeader(for: httpURL), "SOCKS 不走 Proxy-Authorization 头")
        settings.proxy = .manual(ManualProxySettings(kind: .http, host: "p", port: 8080, username: ""))
        XCTAssertNil(settings.preemptiveProxyAuthorizationHeader(for: httpURL), "没用户名不预置")
        XCTAssertNil(NetworkSettings().preemptiveProxyAuthorizationHeader(for: httpURL), "system 代理不预置")
    }

    // MARK: - 认证挑战决策（纯逻辑）

    private func trustChallenge(leaf: String? = nil, valid: Bool = false) -> NetworkChallengeDescription {
        NetworkChallengeDescription(
            authenticationMethod: NSURLAuthenticationMethodServerTrust,
            leafCertificateSHA256: leaf,
            serverTrustIsValid: valid
        )
    }

    func testChallengeServerTrustDefaultHandling() {
        let action = NetworkChallengePolicy.action(for: trustChallenge(), settings: NetworkSettings())
        XCTAssertEqual(action, .performDefaultHandling, "默认交给系统做证书校验")
    }

    func testChallengeServerTrustAllowInsecureTLS() {
        var settings = NetworkSettings()
        settings.allowInsecureTLS = true
        XCTAssertEqual(
            NetworkChallengePolicy.action(for: trustChallenge(leaf: "aa", valid: false), settings: settings),
            .useServerTrustCredential
        )
    }

    func testChallengePinMatchAcceptsWithoutInsecureSwitch() {
        var settings = NetworkSettings()
        settings.pinnedCertificateSHA256 = ["AA:BB:CC"]
        let action = NetworkChallengePolicy.action(for: trustChallenge(leaf: "aabbcc", valid: false), settings: settings)
        XCTAssertEqual(action, .acceptPinnedCertificate)
    }

    func testChallengePinMismatchCancelsEvenWithInsecureTLS() {
        var settings = NetworkSettings()
        settings.allowInsecureTLS = true
        settings.pinnedCertificateSHA256 = ["aabbcc"]
        let action = NetworkChallengePolicy.action(for: trustChallenge(leaf: "ddeeff", valid: false), settings: settings)
        XCTAssertEqual(action, .cancelAuthenticationChallenge, "有白名单时以白名单为准，不命中就拒绝")
    }

    func testChallengeClientCertificateDecision() {
        let challenge = NetworkChallengeDescription(authenticationMethod: NSURLAuthenticationMethodClientCertificate)
        XCTAssertEqual(
            NetworkChallengePolicy.action(for: challenge, settings: NetworkSettings()),
            .performDefaultHandling,
            "没配客户端证书时不拦截"
        )
        var settings = NetworkSettings()
        settings.clientCertificate = ClientCertificateSettings(p12Path: "/tmp/client.p12")
        XCTAssertEqual(
            NetworkChallengePolicy.action(for: challenge, settings: settings),
            .useClientCertificate
        )
    }

    func testChallengeProxyCredentialDecision() {
        let proxyChallenge = NetworkChallengeDescription(
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic,
            isProxy: true
        )
        var settings = NetworkSettings()
        settings.proxy = .manual(ManualProxySettings(host: "proxy.local", port: 8080, username: "alice", password: "pw"))
        XCTAssertEqual(
            NetworkChallengePolicy.action(for: proxyChallenge, settings: settings),
            .useProxyCredential
        )
        // 没用户名 → 交给系统默认处理
        settings.proxy = .manual(ManualProxySettings(host: "proxy.local", port: 8080, username: ""))
        XCTAssertEqual(
            NetworkChallengePolicy.action(for: proxyChallenge, settings: settings),
            .performDefaultHandling
        )
        // 非代理挑战（服务端 401）→ 不拿代理凭据去应答
        let serverChallenge = NetworkChallengeDescription(
            authenticationMethod: NSURLAuthenticationMethodHTTPBasic,
            isProxy: false
        )
        settings.proxy = .manual(ManualProxySettings(host: "proxy.local", port: 8080, username: "alice", password: "pw"))
        XCTAssertEqual(
            NetworkChallengePolicy.action(for: serverChallenge, settings: settings),
            .performDefaultHandling
        )
    }

    func testChallengeOtherMethodsDefaultHandling() {
        let digest = NetworkChallengeDescription(authenticationMethod: NSURLAuthenticationMethodHTTPDigest)
        XCTAssertEqual(NetworkChallengePolicy.action(for: digest, settings: NetworkSettings()), .performDefaultHandling)
    }

    // MARK: - 本机设置存储（UserDefaults suite + 内存 secret store）

    private func makeStore(suite: String) -> (NetworkSettingsStore, UserDefaults) {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = NetworkSettingsStore(
            defaults: defaults,
            secrets: InMemoryNetworkSecretStore()
        )
        return (store, defaults)
    }

    func testStoreRoundTripKeepsSecretsOutOfUserDefaults() throws {
        let suite = "trequest.network.tests.\(UUID().uuidString)"
        let (store, defaults) = makeStore(suite: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        var settings = NetworkSettings()
        settings.proxy = .manual(ManualProxySettings(kind: .http, host: "proxy.local", port: 8080, username: "alice", password: "proxy-pw"))
        settings.clientCertificate = ClientCertificateSettings(p12Path: "/tmp/c.p12", password: "p12-pw")
        settings.allowInsecureTLS = true
        settings.pinnedCertificateSHA256 = ["aabb"]
        store.save(settings)

        let rawDefaults = defaults.data(forKey: NetworkSettingsStore.defaultsKey)
        let rawJSON = String(decoding: try XCTUnwrap(rawDefaults), as: UTF8.self)
        XCTAssertFalse(rawJSON.contains("proxy-pw"), "代理密码不落 UserDefaults")
        XCTAssertFalse(rawJSON.contains("p12-pw"), "p12 密码不落 UserDefaults")

        let secrets = store.secrets as? InMemoryNetworkSecretStore
        XCTAssertEqual(secrets?.snapshot[NetworkSettingsStore.proxyPasswordAccount], "proxy-pw")
        XCTAssertEqual(secrets?.snapshot[NetworkSettingsStore.p12PasswordAccount], "p12-pw")

        let loaded = store.load()
        XCTAssertEqual(loaded.proxy.manual?.host, "proxy.local")
        XCTAssertEqual(loaded.proxy.manual?.port, 8080)
        XCTAssertEqual(loaded.proxy.manual?.username, "alice")
        XCTAssertEqual(loaded.proxy.manual?.password, "proxy-pw", "读取时从 secret store 注入代理密码")
        XCTAssertEqual(loaded.clientCertificate?.password, "p12-pw", "读取时从 secret store 注入 p12 密码")
        XCTAssertTrue(loaded.allowInsecureTLS)
        XCTAssertEqual(loaded.pinnedCertificateSHA256, ["aabb"])
    }

    func testStoreClearsSecretsWhenSwitchingBackToSystem() {
        let suite = "trequest.network.tests.\(UUID().uuidString)"
        let (store, defaults) = makeStore(suite: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        var settings = NetworkSettings()
        settings.proxy = .manual(ManualProxySettings(host: "h", port: 8080, username: "u", password: "pw"))
        settings.clientCertificate = ClientCertificateSettings(p12Path: "/tmp/c.p12", password: "p12pw")
        store.save(settings)

        store.save(NetworkSettings())
        let secrets = store.secrets as? InMemoryNetworkSecretStore
        XCTAssertEqual(secrets?.snapshot, [:], "改回 system / 清掉证书后，旧密码从 secret store 删除")
        let loaded = store.load()
        XCTAssertEqual(loaded.proxy, .system)
        XCTAssertNil(loaded.clientCertificate)
    }

    func testStoreCorruptJSONFallsBackToDefault() {
        let suite = "trequest.network.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not json".utf8), forKey: NetworkSettingsStore.defaultsKey)
        let store = NetworkSettingsStore(defaults: defaults, secrets: InMemoryNetworkSecretStore())
        XCTAssertEqual(store.load(), NetworkSettings())
    }

    func testStoreClearRemovesEverything() {
        let suite = "trequest.network.tests.\(UUID().uuidString)"
        let (store, defaults) = makeStore(suite: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        var settings = NetworkSettings()
        settings.allowInsecureTLS = true
        store.save(settings)
        store.clear()
        XCTAssertNil(defaults.data(forKey: NetworkSettingsStore.defaultsKey))
        XCTAssertEqual(store.load(), NetworkSettings())
    }
}
