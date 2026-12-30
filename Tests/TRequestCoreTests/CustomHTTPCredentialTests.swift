import XCTest
@testable import TRequestCore

/// 线程安全的可变时钟 + 计数（测试用）。
final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    private var counter = 0

    init(_ date: Date) { self.value = date }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }

    func set(_ date: Date) {
        lock.lock()
        value = date
        lock.unlock()
    }

    func increment() {
        lock.lock()
        counter += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return counter
    }
}

/// 自定义 HTTP 凭证提供者：SSRF 白名单、真实本地 stub 服务器 + JSONPath 提取、缓存命中 / 过期重拉、错误、1MB 上限、
/// 额外 header 映射、vault 往返（密文无明文）、Bearer 注入、并发单飞。
final class CustomHTTPCredentialTests: XCTestCase {

    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-custom-http-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func config(endpoint: String, expiresInPath: String? = "$.data.expires_in") -> CustomHTTPCredentialConfig {
        CustomHTTPCredentialConfig(
            endpoint: endpoint,
            method: .post,
            headers: [
                CustomHTTPKeyValue(name: "X-User", value: "{{username}}"),
                CustomHTTPKeyValue(name: "Content-Type", value: "application/json")
            ],
            body: #"{"user":"{{username}}","pass":"{{password}}"}"#,
            variables: [
                CustomHTTPKeyValue(name: "username", value: "alice"),
                CustomHTTPKeyValue(name: "password", value: "p@ss+word")
            ],
            tokenJSONPath: "$.data.token",
            expiresAtJSONPath: nil,
            expiresInJSONPath: expiresInPath,
            tokenType: "Bearer",
            headerName: nil,
            extraHeaderMappings: [
                CustomHTTPHeaderMapping(headerName: "X-Tenant", jsonPath: "$.data.tenant")
            ]
        )
    }

    private func fixedTransport(_ body: String, status: Int = 200, capture: TestCaptureBox<URLRequest?>? = nil) -> CredentialHTTPTransport {
        return { request in
            capture?.set(request)
            return CredentialEndpointResponse(statusCode: status, body: Data(body.utf8))
        }
    }

    // MARK: - SSRF 白名单

    func testLoopbackPolicyAllowsOnlyLoopbackHTTP() {
        let allowed = [
            "http://127.0.0.1:8080/token",
            "https://127.0.0.1/token",
            "http://localhost:3000/api/token",
            "http://[::1]:9000/token?x=1"
        ]
        for raw in allowed {
            XCTAssertNil(LoopbackEndpointPolicy.validationError(for: raw), "应放行 \(raw)")
            XCTAssertTrue(LoopbackEndpointPolicy.isAllowed(URL(string: raw)!), raw)
        }
        let rejected = [
            "https://example.com/token",
            "http://127.0.0.2:8080/token",
            "http://127.0.0.1.evil.com/token",
            "file:///etc/passwd",
            "ftp://127.0.0.1/token",
            "http://user@example.com/token",
            "not a url",
            "",
            "http://169.254.169.254/latest/meta-data",
            "http://10.0.0.1/token"
        ]
        for raw in rejected {
            XCTAssertNotNil(LoopbackEndpointPolicy.validationError(for: raw), "应拒绝 \(raw)")
        }
        XCTAssertTrue(LoopbackEndpointPolicy.validationError(for: "https://example.com/token")?.contains("127.0.0.1") == true)
        XCTAssertTrue(LoopbackEndpointPolicy.validationError(for: "file:///tmp/x")?.contains("http/https") == true)
        XCTAssertTrue(CustomHTTPCredentialConfig(endpoint: "https://example.com/token").validationError != nil)
        XCTAssertNotNil(CustomHTTPCredentialConfig(endpoint: "http://127.0.0.1:1234/t", tokenJSONPath: "").validationError)
        XCTAssertNotNil(CustomHTTPCredentialConfig(endpoint: "http://127.0.0.1:1234/t", tokenJSONPath: "$.data[").validationError)
        XCTAssertNotNil(CustomHTTPCredentialConfig(endpoint: "http://127.0.0.1:1234/t", expiresInJSONPath: "$.[").validationError)
        XCTAssertNotNil(CustomHTTPCredentialConfig(
            endpoint: "http://127.0.0.1:1234/t",
            headers: [CustomHTTPKeyValue(name: "Bad Header", value: "v")]
        ).validationError)
    }

    // MARK: - 真实本地 stub 服务器

    func testFetcherAgainstLocalStubServerExtractsTokenAndHeaders() async throws {
        let received = TestCaptureBox<LocalHTTPTestServer.Request?>(nil)
        let server = try LocalHTTPTestServer { request in
            received.set(request)
            let json = #"{"data":{"token":"tok-real-123","expires_in":120,"tenant":"t-42"}}"#
            return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
        }
        server.start()
        defer { server.stop() }
        let clock = fixedNow
        let fetcher = CustomHTTPCredentialFetcher(clock: { clock })
        let configuration = config(endpoint: "\(server.baseURL)/sso/token")

        let token = try await fetcher.fetchToken(configuration: configuration)
        XCTAssertEqual(token.accessToken, "tok-real-123")
        XCTAssertEqual(token.expiresAt, fixedNow.addingTimeInterval(120))
        XCTAssertEqual(token.extraHeaders, ["X-Tenant": "t-42"])

        let request = try XCTUnwrap(received.get())
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/sso/token")
        XCTAssertEqual(request.headers["x-user"], "alice", "模板变量替换进请求头")
        XCTAssertEqual(request.headers["content-type"], "application/json")
        XCTAssertEqual(request.headers["accept"], "application/json")
        let bodyText = String(decoding: request.body, as: UTF8.self)
        XCTAssertEqual(bodyText, #"{"user":"alice","pass":"p@ss+word"}"#)
        XCTAssertEqual(server.requests.count, 1)
    }

    // MARK: - 过期时间规则

    func testExpiresAtUnixSecondsMillisecondsAndISO8601() async throws {
        let base = fixedNow
        let fetcher = CustomHTTPCredentialFetcher(clock: { base })
        var configuration = config(endpoint: "http://127.0.0.1:9/token", expiresInPath: nil)
        configuration.tokenJSONPath = "$.token"
        configuration.expiresAtJSONPath = "$.exp"

        let secondsBody = #"{"token":"t","exp":1800000300}"#
        let seconds = try await CustomHTTPCredentialFetcher(transport: fixedTransport(secondsBody)).fetchToken(configuration: configuration)
        XCTAssertEqual(seconds.expiresAt, Date(timeIntervalSince1970: 1_800_000_300))

        let msBody = #"{"token":"t","exp":1800000300000}"#
        let millis = try await CustomHTTPCredentialFetcher(transport: fixedTransport(msBody)).fetchToken(configuration: configuration)
        XCTAssertEqual(millis.expiresAt, Date(timeIntervalSince1970: 1_800_000_300))

        let isoBody = #"{"token":"t","exp":"2027-01-15T08:00:00Z"}"#
        let iso = try await CustomHTTPCredentialFetcher(transport: fixedTransport(isoBody)).fetchToken(configuration: configuration)
        XCTAssertEqual(iso.expiresAt, ISO8601DateFormatter().date(from: "2027-01-15T08:00:00Z"))

        let numericStringBody = #"{"token":"t","exp":"1800000300"}"#
        let numericString = try await CustomHTTPCredentialFetcher(transport: fixedTransport(numericStringBody)).fetchToken(configuration: configuration)
        XCTAssertEqual(numericString.expiresAt, Date(timeIntervalSince1970: 1_800_000_300))

        let badBody = #"{"token":"t","exp":"not-a-date"}"#
        do {
            _ = try await CustomHTTPCredentialFetcher(transport: fixedTransport(badBody)).fetchToken(configuration: configuration)
            XCTFail("应报 invalidExpiry")
        } catch let error as CustomHTTPCredentialError {
            XCTAssertEqual(error, .invalidExpiry(field: "$.exp"))
        }

        // expiresIn 字符串数字也认
        let expiresInStringBody = #"{"token":"t","expires_in":"300"}"#
        var stringConfig = configuration
        stringConfig.expiresAtJSONPath = nil
        stringConfig.expiresInJSONPath = "$.expires_in"
        let stringIn = try await CustomHTTPCredentialFetcher(transport: fixedTransport(expiresInStringBody), clock: { base }).fetchToken(configuration: stringConfig)
        XCTAssertEqual(stringIn.expiresAt, base.addingTimeInterval(300))
        _ = fetcher
    }

    // MARK: - 错误（不泄漏响应体 / 超限 / 非法 JSON / 缺 token / 状态码）

    func testFetcherErrorsDoNotLeakBodyAndEnforceStatusJSONAndLimit() async throws {
        var configuration = config(endpoint: "http://127.0.0.1:9/token")

        do {
            _ = try await CustomHTTPCredentialFetcher(transport: fixedTransport(#"{"secret":"body-secret-marker"}"#, status: 500))
                .fetchToken(configuration: configuration)
            XCTFail("应报状态码错误")
        } catch let error as CustomHTTPCredentialError {
            XCTAssertEqual(error, .unexpectedStatus(500))
            XCTAssertFalse(error.localizedDescription.contains("body-secret-marker"))
        }

        do {
            _ = try await CustomHTTPCredentialFetcher(transport: fixedTransport("not json body-secret-marker"))
                .fetchToken(configuration: configuration)
            XCTFail("应报 invalidJSON")
        } catch let error as CustomHTTPCredentialError {
            XCTAssertEqual(error, .invalidJSON)
            XCTAssertFalse(error.localizedDescription.contains("body-secret-marker"))
        }

        do {
            _ = try await CustomHTTPCredentialFetcher(transport: fixedTransport(#"{"data":{"other":"x"}}"#))
                .fetchToken(configuration: configuration)
            XCTFail("应报 tokenNotFound")
        } catch let error as CustomHTTPCredentialError {
            XCTAssertEqual(error, .tokenNotFound(jsonPath: "$.data.token"))
        }

        // 1MB 上限：默认上限的响应体直接拒绝
        let big = Data(repeating: UInt8(ascii: "a"), count: CustomHTTPCredentialFetcher.defaultMaxResponseBytes + 1)
        let bigTransport: CredentialHTTPTransport = { _ in CredentialEndpointResponse(statusCode: 200, body: big) }
        do {
            _ = try await CustomHTTPCredentialFetcher(transport: bigTransport).fetchToken(configuration: configuration)
            XCTFail("应报 responseTooLarge")
        } catch let error as CustomHTTPCredentialError {
            XCTAssertEqual(error, .responseTooLarge(limit: CustomHTTPCredentialFetcher.defaultMaxResponseBytes))
        }

        // 自定义更小上限也生效
        let smallLimit = CustomHTTPCredentialFetcher(transport: fixedTransport(#"{"data":{"token":"abc"}}"#), maxResponseBytes: 10)
        do {
            _ = try await smallLimit.fetchToken(configuration: configuration)
            XCTFail("应报 responseTooLarge")
        } catch let error as CustomHTTPCredentialError {
            XCTAssertEqual(error, .responseTooLarge(limit: 10))
        }

        // fetcher 自身再次校验 host（绕过 config.validationError 也拦不住）
        configuration.endpoint = "https://evil.example.com/token"
        do {
            _ = try await CustomHTTPCredentialFetcher(transport: fixedTransport(#"{"data":{"token":"abc"}}"#))
                .fetchToken(configuration: configuration)
            XCTFail("非 loopback 应拒绝")
        } catch let error as CustomHTTPCredentialError {
            guard case .invalidConfiguration(let message) = error else {
                return XCTFail("应报 invalidConfiguration，实际 \(error)")
            }
            XCTAssertTrue(message.contains("127.0.0.1"))
        }
    }

    // MARK: - 缓存命中 / 过期重拉 / 服务层 + 并发单飞

    private func makeVaultWithCustom(
        clock: MutableClock,
        configuration: CustomHTTPCredentialConfig,
        cached: CustomHTTPCachedToken? = nil,
        id: String = "cred-custom"
    ) throws -> (vault: CredentialVault, credential: StoredCredential) {
        let dir = makeTemporaryDirectory()
        let vault = CredentialVault(directoryURL: dir, keyProvider: InMemoryMasterKeyProvider())
        let credential = StoredCredential(
            id: id,
            name: "本地 SSO",
            kind: .customHTTP,
            secret: .customHTTP(CustomHTTPStoredState(configuration: configuration, cachedToken: cached))
        )
        try vault.save(credential)
        return (vault, credential)
    }

    func testTokenServiceCachesUntilExpiryThenRefetches() async throws {
        let clock = MutableClock(fixedNow)
        let configuration = config(endpoint: "http://127.0.0.1:9/token", expiresInPath: "$.data.expires_in")
        let (vault, _) = try makeVaultWithCustom(clock: clock, configuration: configuration)
        let counter = MutableClock(fixedNow)
        let transport: CredentialHTTPTransport = { _ in
            counter.increment()
            return CredentialEndpointResponse(statusCode: 200, body: Data(#"{"data":{"token":"tok-\#(counter.count)","expires_in":3600}}"#.utf8))
        }
        let service = CredentialTokenService(store: vault, transport: transport, clock: { clock.now })

        let firstResult = await service.ensureFresh(credentialID: "cred-custom")
        let first = try XCTUnwrap(firstResult)
        XCTAssertEqual(first.secretValue, "tok-1")
        XCTAssertEqual(counter.count, 1)
        XCTAssertEqual(try vault.loadCredential(id: "cred-custom")?.secretValue, "tok-1", "缓存的 token 写回 vault")

        // 未过期 → 不重复请求
        clock.advance(1000)
        let secondResult = await service.ensureFresh(credentialID: "cred-custom")
        let second = try XCTUnwrap(secondResult)
        XCTAssertEqual(second.secretValue, "tok-1")
        XCTAssertEqual(counter.count, 1)

        // 进入提前刷新窗口（到期前 60 秒）→ 重拉
        clock.advance(2600) // total 3600 → expiresAt - now = 0
        let thirdResult = await service.ensureFresh(credentialID: "cred-custom")
        let third = try XCTUnwrap(thirdResult)
        XCTAssertEqual(third.secretValue, "tok-2")
        XCTAssertEqual(counter.count, 2)
    }

    func testCustomHTTPWithoutExpiryNeverRefetches() async throws {
        let clock = MutableClock(fixedNow)
        var configuration = config(endpoint: "http://127.0.0.1:9/token")
        configuration.expiresInJSONPath = nil
        let (vault, _) = try makeVaultWithCustom(clock: clock, configuration: configuration)
        let counter = MutableClock(fixedNow)
        let transport: CredentialHTTPTransport = { _ in
            counter.increment()
            return CredentialEndpointResponse(statusCode: 200, body: Data(#"{"data":{"token":"tok-eternal"}}"#.utf8))
        }
        let service = CredentialTokenService(store: vault, transport: transport, clock: { clock.now })
        _ = await service.ensureFresh(credentialID: "cred-custom")
        clock.advance(3600 * 24 * 30)
        let again = await service.ensureFresh(credentialID: "cred-custom")
        XCTAssertEqual(again?.secretValue, "tok-eternal")
        XCTAssertEqual(counter.count, 1)
    }

    func testConcurrentEnsureFreshSingleFlight() async throws {
        let clock = MutableClock(fixedNow)
        let configuration = config(endpoint: "http://127.0.0.1:9/token", expiresInPath: "$.data.expires_in")
        let (vault, _) = try makeVaultWithCustom(clock: clock, configuration: configuration)
        let counter = MutableClock(fixedNow)
        let transport: CredentialHTTPTransport = { _ in
            counter.increment()
            try? await Task.sleep(nanoseconds: 150_000_000)
            return CredentialEndpointResponse(statusCode: 200, body: Data(#"{"data":{"token":"tok-shared","expires_in":3600}}"#.utf8))
        }
        let service = CredentialTokenService(store: vault, transport: transport, clock: { clock.now })

        let results = await withTaskGroup(of: StoredCredential?.self) { group in
            for _ in 0..<6 {
                group.addTask { await service.ensureFresh(credentialID: "cred-custom") }
            }
            var collected: [StoredCredential?] = []
            for await item in group { collected.append(item) }
            return collected
        }
        XCTAssertEqual(counter.count, 1, "并发刷新只发一次请求（single-flight）")
        XCTAssertEqual(results.compactMap { $0?.secretValue }, Array(repeating: "tok-shared", count: 6))
    }

    func testTokenServiceFailureReportsErrorAndReturnsNil() async throws {
        let clock = MutableClock(fixedNow)
        let configuration = config(endpoint: "http://127.0.0.1:9/token", expiresInPath: "$.data.expires_in")
        let (vault, _) = try makeVaultWithCustom(clock: clock, configuration: configuration)
        let transport: CredentialHTTPTransport = { _ in
            CredentialEndpointResponse(statusCode: 503, body: Data("secret-body-marker".utf8))
        }
        let service = CredentialTokenService(store: vault, transport: transport, clock: { clock.now })
        let result = await service.ensureFresh(credentialID: "cred-custom")
        XCTAssertNil(result)
        let error = await service.lastError(for: "cred-custom")
        XCTAssertTrue(error?.contains("503") == true)
        XCTAssertFalse(error?.contains("secret-body-marker") == true)
        _ = configuration
    }

    // MARK: - vault 往返 / 密文无明文 / AuthInjector 注入 / 缓存

    func testVaultRoundtripCustomHTTPNoPlaintextAndInjection() throws {
        let dir = makeTemporaryDirectory()
        let vault = CredentialVault(directoryURL: dir, keyProvider: InMemoryMasterKeyProvider())
        let configuration = config(endpoint: "http://127.0.0.1:8080/token")
        let state = CustomHTTPStoredState(
            configuration: configuration,
            cachedToken: CustomHTTPCachedToken(
                accessToken: "custom-token-明文-777",
                expiresAt: fixedNow.addingTimeInterval(3600),
                fetchedAt: fixedNow,
                extraHeaders: ["X-Tenant": "tenant-明文-888"]
            )
        )
        let credential = StoredCredential(id: "cred-custom", name: "本地 SSO", kind: .customHTTP, secret: .customHTTP(state), updatedAt: fixedNow)
        try vault.save(credential)
        XCTAssertEqual(try vault.loadCredential(id: "cred-custom"), credential)
        XCTAssertEqual(vault.snapshot().credentials.map(\.kind), [.customHTTP])

        let text = try String(contentsOf: vault.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("p@ss+word"))
        XCTAssertFalse(text.contains("custom-token-明文-777"))
        XCTAssertFalse(text.contains("tenant-明文-888"))

        // 注入：Bearer + 额外头
        let outcome = AuthInjector.inject(auth: .credentialRef("cred-custom"), credentials: CredentialTable([credential]), now: fixedNow)
        XCTAssertEqual(outcome.unresolvedCredentials, [])
        XCTAssertEqual(outcome.headers, [
            HeaderField(name: "Authorization", value: "Bearer custom-token-明文-777"),
            HeaderField(name: "X-Tenant", value: "tenant-明文-888")
        ])

        // 手写 Authorization 优先（额外头仍加）
        let explicit = HeaderField(name: "authorization", value: "Manual xyz")
        let withExplicit = AuthInjector.inject(auth: .credentialRef("cred-custom"), headers: [explicit], credentials: CredentialTable([credential]), now: fixedNow)
        XCTAssertEqual(withExplicit.headers.first, explicit)
        XCTAssertEqual(withExplicit.headers.contains { $0.name == "X-Tenant" }, true)
        XCTAssertEqual(withExplicit.notes.count, 1)
        XCTAssertTrue(withExplicit.notes[0].contains("手写优先"))

        // 过期 → 未解析
        let expired = AuthInjector.inject(auth: .credentialRef("cred-custom"), credentials: CredentialTable([credential]), now: fixedNow.addingTimeInterval(3700))
        XCTAssertEqual(expired.unresolvedCredentials, ["cred-custom"])
        XCTAssertTrue(expired.headers.isEmpty)

        // 没有 token → 未解析
        var noToken = state
        noToken.cachedToken = nil
        let missingToken = StoredCredential(id: "cred-custom", name: "本地 SSO", kind: .customHTTP, secret: .customHTTP(noToken))
        let unresolved = AuthInjector.inject(auth: .credentialRef("cred-custom"), credentials: CredentialTable([missingToken]))
        XCTAssertEqual(unresolved.unresolvedCredentials, ["cred-custom"])
    }

    func testCustomHeaderNameAndEmptyTokenType() throws {
        var configuration = config(endpoint: "http://127.0.0.1:8080/token")
        configuration.headerName = "X-SSO-Token"
        configuration.tokenType = ""
        let credential = StoredCredential(
            id: "cred-custom",
            name: "Custom",
            kind: .customHTTP,
            secret: .customHTTP(CustomHTTPStoredState(
                configuration: configuration,
                cachedToken: CustomHTTPCachedToken(accessToken: "raw-token", expiresAt: nil, fetchedAt: fixedNow)
            ))
        )
        let outcome = AuthInjector.inject(auth: .credentialRef("cred-custom"), credentials: CredentialTable([credential]), now: fixedNow)
        XCTAssertEqual(outcome.headers, [HeaderField(name: "X-SSO-Token", value: "raw-token")])
        XCTAssertEqual(configuration.authorizationHeaderValue(token: "raw-token"), "raw-token")
    }

    // MARK: - CredentialCache + TokenService 集成（刷新失败 → 未解析）

    func testCredentialCacheRefreshTokensSuccessAndFailure() async throws {
        let clock = MutableClock(fixedNow)
        let configuration = config(endpoint: "http://127.0.0.1:9/token", expiresInPath: "$.data.expires_in")
        let (vault, _) = try makeVaultWithCustom(clock: clock, configuration: configuration)
        let okTransport: CredentialHTTPTransport = { _ in
            CredentialEndpointResponse(statusCode: 200, body: Data(#"{"data":{"token":"tok-fresh","expires_in":3600}}"#.utf8))
        }
        let okService = CredentialTokenService(store: vault, transport: okTransport, clock: { clock.now })
        let cache = CredentialCache(vault, tokenService: okService)
        await cache.refreshTokens(for: ["cred-custom", "cred-custom"])
        let credential = try XCTUnwrap(cache.credential(id: "cred-custom"))
        XCTAssertEqual(credential.secretValue, "tok-fresh")

        clock.advance(4000) // 让缓存 token 过期
        let failTransport: CredentialHTTPTransport = { _ in CredentialEndpointResponse(statusCode: 500) }
        let failService = CredentialTokenService(store: vault, transport: failTransport, clock: { clock.now })
        let failingCache = CredentialCache(vault, tokenService: failService)
        await failingCache.refreshTokens(for: ["cred-custom"])
        XCTAssertNil(failingCache.credential(id: "cred-custom"), "刷新失败 → credential(id:) 返回 nil")
        let outcome = AuthInjector.inject(auth: .credentialRef("cred-custom"), credentials: failingCache)
        XCTAssertEqual(outcome.unresolvedCredentials, ["cred-custom"])
    }

    // MARK: - OAuth2 刷新（service 层）与 401 重试 / 扫描

    func testOAuth2ServiceRefreshSuccessAndFailure() async throws {
        let clock = MutableClock(fixedNow)
        let dir = makeTemporaryDirectory()
        let vault = CredentialVault(directoryURL: dir, keyProvider: InMemoryMasterKeyProvider())
        let config = OAuth2Configuration(
            authorizationEndpoint: "https://auth.example.com/authorize",
            tokenEndpoint: "https://auth.example.com/token",
            clientID: "client-1",
            clientSecret: nil,
            redirectURI: "trequest://oauth/callback",
            scopes: ["read"],
            clientAuthentication: .none
        )
        let expiredToken = OAuth2Token(accessToken: "old-at", refreshToken: "rt-1", expiresAt: fixedNow.addingTimeInterval(30))
        let credential = StoredCredential(id: "cred-oauth", name: "OAuth", kind: .oauth2, secret: .oauth2(OAuth2StoredState(configuration: config, token: expiredToken)))
        try vault.save(credential)

        let counter = MutableClock(fixedNow)
        let transport: CredentialHTTPTransport = { request in
            counter.increment()
            let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            XCTAssertTrue(form.contains("grant_type=refresh_token"))
            XCTAssertTrue(form.contains("refresh_token=rt-1"))
            return CredentialEndpointResponse(statusCode: 200, body: Data(#"{"access_token":"new-at","expires_in":3600}"#.utf8))
        }
        let service = CredentialTokenService(store: vault, transport: transport, clock: { clock.now })
        let refreshedResult = await service.ensureFresh(credentialID: "cred-oauth")
        let refreshed = try XCTUnwrap(refreshedResult)
        XCTAssertEqual(refreshed.secretValue, "new-at")
        guard case .oauth2(let state) = refreshed.secret else { return XCTFail("应是 oauth2") }
        XCTAssertEqual(state.token?.refreshToken, "rt-1", "响应没给新 refresh_token 沿用旧的")
        XCTAssertEqual(counter.count, 1)
        XCTAssertEqual(try vault.loadCredential(id: "cred-oauth")?.secretValue, "new-at")
        XCTAssertEqual(AuthInjector.inject(auth: .credentialRef("cred-oauth"), credentials: CredentialTable([refreshed]), now: clock.now).headers, [
            HeaderField(name: "Authorization", value: "Bearer new-at")
        ])

        // 无 refresh_token 且过期 → nil
        let stuck = OAuth2Token(accessToken: "stuck-at", refreshToken: nil, expiresAt: fixedNow.addingTimeInterval(-10))
        let stuckCredential = StoredCredential(id: "cred-stuck", name: "Stuck", kind: .oauth2, secret: .oauth2(OAuth2StoredState(configuration: config, token: stuck)))
        try vault.save(stuckCredential)
        let stuckResult = await service.ensureFresh(credentialID: "cred-stuck")
        XCTAssertNil(stuckResult)
        let error = await service.lastError(for: "cred-stuck")
        XCTAssertTrue(error?.contains("refresh_token") == true)

        // 刷新失败（400 invalid_grant）
        let failTransport: CredentialHTTPTransport = { _ in
            CredentialEndpointResponse(statusCode: 400, body: Data(#"{"error":"invalid_grant"}"#.utf8))
        }
        let failService = CredentialTokenService(store: vault, transport: failTransport, clock: { clock.now })
        let failed = await failService.refresh(credential: refreshed)
        XCTAssertNil(failed)
        let failError = await failService.lastError(for: "cred-oauth")
        XCTAssertTrue(failError?.contains("invalid_grant") == true)
    }

    func testOAuth2ConcurrentRefreshSingleFlight() async throws {
        let clock = MutableClock(fixedNow)
        let dir = makeTemporaryDirectory()
        let vault = CredentialVault(directoryURL: dir, keyProvider: InMemoryMasterKeyProvider())
        let config = OAuth2Configuration(
            authorizationEndpoint: "https://auth.example.com/authorize",
            tokenEndpoint: "https://auth.example.com/token",
            clientID: "client-1",
            redirectURI: "trequest://oauth/callback",
            clientAuthentication: .none
        )
        let expired = OAuth2Token(accessToken: "old", refreshToken: "rt", expiresAt: fixedNow.addingTimeInterval(-100))
        try vault.save(StoredCredential(id: "cred-oauth", name: "O", kind: .oauth2, secret: .oauth2(OAuth2StoredState(configuration: config, token: expired))))
        let counter = MutableClock(fixedNow)
        let transport: CredentialHTTPTransport = { _ in
            counter.increment()
            try? await Task.sleep(nanoseconds: 150_000_000)
            return CredentialEndpointResponse(statusCode: 200, body: Data(#"{"access_token":"fresh","expires_in":3600}"#.utf8))
        }
        let service = CredentialTokenService(store: vault, transport: transport, clock: { clock.now })
        let values = await withTaskGroup(of: String?.self) { group in
            for _ in 0..<5 {
                group.addTask { await service.ensureFresh(credentialID: "cred-oauth")?.secretValue }
            }
            var out: [String?] = []
            for await value in group { out.append(value) }
            return out
        }
        XCTAssertEqual(counter.count, 1)
        XCTAssertEqual(values.compactMap { $0 }, Array(repeating: "fresh", count: 5))
    }

    func testCredentialReferenceScannerAndRetryPolicy() {
        let request = APIRequest(
            name: "r",
            method: .get,
            url: "https://api.test/{{cred:from-url}}?a={{ cred:from-query }}",
            headers: [KeyValueItem(key: "X-A", value: "{{cred:url-token}}")],
            body: .raw(text: "{{cred:body-id}} {{cred:from-url}}", contentType: "application/json"),
            auth: .credentialRef("from-auth")
        )
        XCTAssertEqual(
            CredentialReferenceScanner.credentialIDs(in: request),
            ["from-auth", "from-url", "from-query", "url-token", "body-id"]
        )
        let kinds: [String: CredentialKind] = ["from-auth": .oauth2, "from-url": .customHTTP, "body-id": .bearer]
        XCTAssertEqual(
            CredentialAuthRetry.refreshCandidateIDs(statusCode: 401, alreadyRetried: false, request: request, credentialKinds: kinds),
            ["from-auth", "from-url"]
        )
        XCTAssertEqual(CredentialAuthRetry.refreshCandidateIDs(statusCode: 401, alreadyRetried: true, request: request, credentialKinds: kinds), [])
        XCTAssertEqual(CredentialAuthRetry.refreshCandidateIDs(statusCode: 403, alreadyRetried: false, request: request, credentialKinds: kinds), [])
        // 只有普通凭证 → 不重试
        let bearerOnly = APIRequest(name: "b", method: .get, url: "https://api.test", auth: .credentialRef("from-auth"))
        XCTAssertEqual(CredentialAuthRetry.refreshCandidateIDs(statusCode: 401, alreadyRetried: false, request: bearerOnly, credentialKinds: ["from-auth": .bearer]), [])
    }
}
