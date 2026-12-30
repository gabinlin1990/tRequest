import XCTest
@testable import TRequestCore

/// 认证注入（Basic / Bearer / API Key）、冲突策略（显式优先）、`{{cred:id}}` 占位符、
/// 以及 RequestPreparer / HTTPClient 的接入。
final class AuthInjectorTests: XCTestCase {

    private func basicCredential(
        id: String = "cred-basic",
        username: String = "alice",
        password: String = "s3cr:et",
        name: String = "Basic 账号"
    ) -> StoredCredential {
        StoredCredential(id: id, name: name, kind: .basic, secret: .basic(username: username, password: password))
    }

    private func bearerCredential(id: String = "cred-bearer", token: String = "tok-123", name: String = "Bearer 令牌") -> StoredCredential {
        StoredCredential(id: id, name: name, kind: .bearer, secret: .bearer(token: token))
    }

    private func apiKeyCredential(
        id: String = "cred-apikey",
        key: String = "key-456",
        headerName: String? = nil,
        queryParamName: String? = nil,
        name: String = "API Key"
    ) -> StoredCredential {
        StoredCredential(id: id, name: name, kind: .apiKey, secret: .apiKey(key: key), headerName: headerName, queryParamName: queryParamName)
    }

    private func header(_ name: String, in headers: [HeaderField]) -> String? {
        headers.last { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    // MARK: - 三种类型注入

    func testBasicInjectsAuthorizationHeader() {
        let outcome = AuthInjector.inject(
            auth: .credentialRef("cred-basic"),
            credentials: CredentialTable([basicCredential()])
        )
        let expected = "Basic " + Data("alice:s3cr:et".utf8).base64EncodedString()
        XCTAssertEqual(outcome.headers, [HeaderField(name: "Authorization", value: expected)])
        XCTAssertEqual(outcome.queryItems, [])
        XCTAssertEqual(outcome.unresolvedCredentials, [])
        XCTAssertEqual(outcome.notes, [])
    }

    func testBearerInjectsAuthorizationHeader() {
        let outcome = AuthInjector.inject(
            auth: .credentialRef("cred-bearer"),
            credentials: CredentialTable([bearerCredential()])
        )
        XCTAssertEqual(outcome.headers, [HeaderField(name: "Authorization", value: "Bearer tok-123")])
        XCTAssertEqual(outcome.unresolvedCredentials, [])
        XCTAssertEqual(outcome.notes, [])
    }

    func testAPIKeyInjectsDefaultHeaderName() {
        let outcome = AuthInjector.inject(
            auth: .credentialRef("cred-apikey"),
            credentials: CredentialTable([apiKeyCredential()])
        )
        XCTAssertEqual(outcome.headers, [HeaderField(name: "X-API-Key", value: "key-456")])
        XCTAssertEqual(outcome.queryItems, [])
    }

    func testAPIKeyInjectsCustomHeaderName() {
        let outcome = AuthInjector.inject(
            auth: .credentialRef("cred-apikey"),
            headers: [HeaderField(name: "Accept", value: "application/json")],
            credentials: CredentialTable([apiKeyCredential(headerName: "  X-Custom-Key ")])
        )
        XCTAssertEqual(outcome.headers.map(\.name), ["Accept", "X-Custom-Key"])
        XCTAssertEqual(header("X-Custom-Key", in: outcome.headers), "key-456")
    }

    func testAPIKeyWithQueryParamInjectsIntoQueryInsteadOfHeader() {
        let query = URLQueryItem(name: "existing", value: "1")
        let outcome = AuthInjector.inject(
            auth: .credentialRef("cred-apikey"),
            queryItems: [query],
            credentials: CredentialTable([apiKeyCredential(headerName: "X-Should-Not-Use", queryParamName: "api_key")])
        )
        XCTAssertEqual(outcome.headers, [], "走 query 时不加请求头")
        XCTAssertEqual(outcome.queryItems, [query, URLQueryItem(name: "api_key", value: "key-456")])
        XCTAssertEqual(outcome.notes, [])
    }

    func testBasicSupportsUnicodeAndColonInPassword() {
        let credential = basicCredential(username: "张三", password: "a:b:c")
        let outcome = AuthInjector.inject(auth: .credentialRef("cred-basic"), credentials: CredentialTable([credential]))
        let value = try? XCTUnwrap(header("Authorization", in: outcome.headers))
        XCTAssertEqual(value, "Basic " + Data("张三:a:b:c".utf8).base64EncodedString())
        let decoded = Data(base64Encoded: String((value ?? "").dropFirst("Basic ".count)))
        XCTAssertEqual(decoded.map { String(decoding: $0, as: UTF8.self) }, "张三:a:b:c")
    }

    // MARK: - 冲突策略：显式优先

    func testExplicitAuthorizationHeaderWinsOverBearerAndBasic() {
        let explicit = HeaderField(name: "authorization", value: "Bearer manual-token")
        let table = CredentialTable([bearerCredential(), basicCredential()])

        for id in ["cred-bearer", "cred-basic"] {
            let outcome = AuthInjector.inject(
                auth: .credentialRef(id),
                headers: [explicit],
                credentials: table
            )
            XCTAssertEqual(outcome.headers, [explicit], "显式手写的 Authorization 不被覆盖、不重复加")
            XCTAssertEqual(outcome.unresolvedCredentials, [])
            XCTAssertEqual(outcome.notes.count, 1)
            XCTAssertTrue(outcome.notes[0].contains("Authorization"))
            XCTAssertTrue(outcome.notes[0].contains("手写优先"))
        }
    }

    func testExplicitAPIKeyHeaderWinsCaseInsensitively() {
        let outcome = AuthInjector.inject(
            auth: .credentialRef("cred-apikey"),
            headers: [HeaderField(name: "x-api-key", value: "manual-key")],
            credentials: CredentialTable([apiKeyCredential(headerName: "X-API-Key")])
        )
        XCTAssertEqual(outcome.headers, [HeaderField(name: "x-api-key", value: "manual-key")])
        XCTAssertEqual(outcome.notes.count, 1)
        XCTAssertTrue(outcome.notes[0].contains("手写优先"))
    }

    func testExplicitQueryParamWinsOverAPIKeyQuery() {
        let outcome = AuthInjector.inject(
            auth: .credentialRef("cred-apikey"),
            queryItems: [URLQueryItem(name: "api_key", value: "manual")],
            credentials: CredentialTable([apiKeyCredential(queryParamName: "api_key")])
        )
        XCTAssertEqual(outcome.queryItems, [URLQueryItem(name: "api_key", value: "manual")])
        XCTAssertEqual(outcome.headers, [])
        XCTAssertEqual(outcome.notes.count, 1)
        XCTAssertTrue(outcome.notes[0].contains("api_key"))
        XCTAssertTrue(outcome.notes[0].contains("显式参数优先"))
    }

    // MARK: - 缺失 / 不支持 / 错配

    func testMissingCredentialIsRecordedAsUnresolved() {
        let table = CredentialTable([bearerCredential()])
        let outcome = AuthInjector.inject(auth: .credentialRef("cred-missing"), credentials: table)
        XCTAssertEqual(outcome.unresolvedCredentials, ["cred-missing"])
        XCTAssertEqual(outcome.headers, [])
        XCTAssertEqual(outcome.queryItems, [])
        XCTAssertEqual(outcome.notes, [])

        let noStore = AuthInjector.inject(auth: .credentialRef("cred-missing"), credentials: nil)
        XCTAssertEqual(noStore.unresolvedCredentials, ["cred-missing"])
        XCTAssertEqual(noStore.headers, [])
    }

    func testNoneAuthAndBlankCredentialIDAreNoOps() {
        let headers = [HeaderField(name: "Accept", value: "*/*")]
        let query = [URLQueryItem(name: "a", value: "b")]
        let table = CredentialTable([bearerCredential()])

        let none = AuthInjector.inject(auth: .none, headers: headers, queryItems: query, credentials: table)
        XCTAssertEqual(none.headers, headers)
        XCTAssertEqual(none.queryItems, query)
        XCTAssertEqual(none.unresolvedCredentials, [])
        XCTAssertEqual(none.notes, [])

        let blank = AuthInjector.inject(auth: .credentialRef("   "), headers: headers, queryItems: query, credentials: table)
        XCTAssertEqual(blank.headers, headers)
        XCTAssertEqual(blank.queryItems, query)
        XCTAssertEqual(blank.unresolvedCredentials, [], "空白 id 等同于不认证")
        XCTAssertEqual(blank.notes, [])
    }

    func testOAuth2WithoutTokenIsUnresolvedWithNote() {
        let state = OAuth2StoredState(configuration: OAuth2Configuration(
            authorizationEndpoint: "https://auth.example.com/authorize",
            tokenEndpoint: "https://auth.example.com/token",
            clientID: "client-1"
        ), token: nil)
        let oauth = StoredCredential(id: "cred-oauth", name: "OAuth", kind: .oauth2, secret: .oauth2(state))
        let outcome = AuthInjector.inject(auth: .credentialRef("cred-oauth"), credentials: CredentialTable([oauth]))
        XCTAssertEqual(outcome.unresolvedCredentials, ["cred-oauth"])
        XCTAssertEqual(outcome.headers, [])
        XCTAssertEqual(outcome.notes.count, 1)
        XCTAssertTrue(outcome.notes[0].contains("OAuth2"))
        XCTAssertTrue(outcome.notes[0].contains("尚未完成"))
    }

    func testOAuth2WithValidTokenInjectsBearer() {
        let future = Date(timeIntervalSince1970: 2_000_000_000)
        let now = Date(timeIntervalSince1970: 1_900_000_000)
        let state = OAuth2StoredState(configuration: OAuth2Configuration(
            authorizationEndpoint: "https://auth.example.com/authorize",
            tokenEndpoint: "https://auth.example.com/token",
            clientID: "client-1"
        ), token: OAuth2Token(accessToken: "oauth-at", expiresAt: future))
        let oauth = StoredCredential(id: "cred-oauth", name: "OAuth", kind: .oauth2, secret: .oauth2(state))
        let outcome = AuthInjector.inject(auth: .credentialRef("cred-oauth"), credentials: CredentialTable([oauth]), now: now)
        XCTAssertEqual(outcome.unresolvedCredentials, [])
        XCTAssertEqual(outcome.headers, [HeaderField(name: "Authorization", value: "Bearer oauth-at")])

        // 过期 → unresolved
        let expired = AuthInjector.inject(auth: .credentialRef("cred-oauth"), credentials: CredentialTable([oauth]), now: future.addingTimeInterval(10))
        XCTAssertEqual(expired.unresolvedCredentials, ["cred-oauth"])
        XCTAssertTrue(expired.headers.isEmpty)
    }

    func testKindMismatchIsUnresolvedWithNote() {
        let mismatch = StoredCredential(id: "cred-bad", name: "错配", kind: .bearer, secret: .apiKey(key: "k"))
        let outcome = AuthInjector.inject(auth: .credentialRef("cred-bad"), credentials: CredentialTable([mismatch]))
        XCTAssertEqual(outcome.unresolvedCredentials, ["cred-bad"])
        XCTAssertEqual(outcome.headers, [])
        XCTAssertEqual(outcome.notes.count, 1)
        XCTAssertTrue(outcome.notes[0].contains("对不上"))
    }

    // MARK: - {{cred:id}} 占位符

    func testCredentialPlaceholderResolvesAllKindsBySecretValue() throws {
        let table = CredentialTable([
            basicCredential(username: "u", password: "p"),
            bearerCredential(token: "tok-placeholder"),
            apiKeyCredential(key: "key-placeholder"),
        ])
        let provider = try XCTUnwrap(CredentialPlaceholder.makeProvider(credentials: table))
        XCTAssertEqual(provider("cred:cred-basic"), Data("u:p".utf8).base64EncodedString())
        XCTAssertEqual(provider("cred:cred-bearer"), "tok-placeholder")
        XCTAssertEqual(provider("cred:cred-apikey"), "key-placeholder")
        XCTAssertNil(provider("cred:cred-missing"))
        XCTAssertNil(provider("cred:   "))
        XCTAssertNil(provider("cred:"))
        XCTAssertNil(provider("someVariable"), "非 cred: 前缀交回普通变量解析")
        XCTAssertNil(provider("credential:x"), "前缀必须完整是 cred:")
        XCTAssertNil(CredentialPlaceholder.makeProvider(credentials: nil))
    }

    func testCredentialPlaceholderUsesTrimmedID() throws {
        let provider = try XCTUnwrap(CredentialPlaceholder.makeProvider(credentials: CredentialTable([bearerCredential()])))
        XCTAssertEqual(provider("cred: cred-bearer "), "tok-123")
    }

    // MARK: - RequestPreparer 集成

    func testPrepareInjectsBearerAuthAndResolvesCredentialPlaceholder() throws {
        let table = CredentialTable([bearerCredential(token: "tok-abc")])
        let request = APIRequest(
            method: .get,
            url: "https://api.test/me",
            headers: [KeyValueItem(key: "X-Copy", value: "{{cred:cred-bearer}}")],
            auth: .credentialRef("cred-bearer")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil, credentials: table)
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer tok-abc")
        XCTAssertEqual(preparation.headerValue(for: "X-Copy"), "tok-abc")
        XCTAssertTrue(preparation.unresolved.isEmpty)
        XCTAssertTrue(preparation.notes.isEmpty)
    }

    func testPrepareInjectsBasicAuthAndAPIKeyQueryIntoFinalURL() throws {
        let table = CredentialTable([
            basicCredential(username: "bob", password: "pw"),
            apiKeyCredential(key: "secret-key", queryParamName: "api_key"),
        ])

        let basicRequest = APIRequest(method: .get, url: "https://api.test/a", auth: .credentialRef("cred-basic"))
        let basicPreparation = try RequestPreparer.prepare(basicRequest, variables: [:], credentials: table)
        XCTAssertEqual(
            basicPreparation.headerValue(for: "Authorization"),
            "Basic " + Data("bob:pw".utf8).base64EncodedString()
        )

        let keyRequest = APIRequest(
            method: .get,
            url: "https://api.test/a?x=1",
            queryItems: [KeyValueItem(key: "q", value: "2")],
            auth: .credentialRef("cred-apikey")
        )
        let keyPreparation = try RequestPreparer.prepare(keyRequest, environment: nil, credentials: table)
        let components = try XCTUnwrap(URLComponents(url: keyPreparation.url, resolvingAgainstBaseURL: false))
        let items = components.queryItems ?? []
        XCTAssertEqual(items.map(\.name), ["x", "q", "api_key"])
        XCTAssertEqual(items.last?.value, "secret-key")
        XCTAssertNil(keyPreparation.headerValue(for: "Authorization"))
        XCTAssertNil(keyPreparation.headerValue(for: "X-API-Key"))
    }

    func testPrepareReportsUnresolvedAuthCredentialWithoutBlocking() throws {
        let request = APIRequest(method: .get, url: "https://api.test/a", auth: .credentialRef("cred-missing"))
        let preparation = try RequestPreparer.prepare(request, environment: nil, credentials: CredentialTable([bearerCredential()]))
        XCTAssertEqual(preparation.unresolvedCredentials, ["cred-missing"])
        XCTAssertNil(preparation.headerValue(for: "Authorization"))
        XCTAssertEqual(preparation.url.absoluteString, "https://api.test/a", "照常准备请求，不拦发送")
        XCTAssertEqual(preparation.resolvedUnresolvedHint, "未解析凭证：cred-missing")
    }

    func testPrepareWithoutCredentialsStillReportsAuthReference() throws {
        let request = APIRequest(method: .get, url: "https://api.test/a", auth: .credentialRef("cred-1"))
        let preparation = try RequestPreparer.prepare(request, environment: nil)
        XCTAssertEqual(preparation.unresolvedCredentials, ["cred-1"])
        XCTAssertNil(preparation.headerValue(for: "Authorization"))
    }

    func testPrepareExplicitAuthorizationHeaderWinsAndCarriesNote() throws {
        let table = CredentialTable([bearerCredential(token: "from-vault")])
        let request = APIRequest(
            method: .get,
            url: "https://api.test/a",
            headers: [KeyValueItem(key: "Authorization", value: "Bearer manual")],
            auth: .credentialRef("cred-bearer")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil, credentials: table)
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer manual")
        XCTAssertEqual(preparation.headers.filter { $0.name.caseInsensitiveCompare("Authorization") == .orderedSame }.count, 1)
        XCTAssertEqual(preparation.notes.count, 1)
        XCTAssertTrue(preparation.notes[0].contains("手写优先"))
        XCTAssertTrue(preparation.unresolved.isEmpty)
    }

    func testPrepareExplicitHeaderNameWithVariableResolvedBeforeConflictCheck() throws {
        // 请求头名是 {{authHeader}} → 解析成 Authorization 后，认证注入应识别为同名、不覆盖。
        let table = CredentialTable([bearerCredential(token: "from-vault")])
        let request = APIRequest(
            method: .get,
            url: "https://api.test/a",
            headers: [KeyValueItem(key: "{{authHeader}}", value: "Bearer manual")],
            auth: .credentialRef("cred-bearer")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil, overrides: ["authHeader": "Authorization"], credentials: table)
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer manual")
        XCTAssertEqual(preparation.notes.count, 1)
    }

    func testPrepareExplicitCredentialProviderTakesPrecedenceOverCredentials() throws {
        let table = CredentialTable([bearerCredential(token: "from-vault")])
        let request = APIRequest(
            method: .get,
            url: "https://api.test/a",
            headers: [KeyValueItem(key: "X-Token", value: "{{cred:cred-bearer}}")]
        )
        let preparation = try RequestPreparer.prepare(
            request,
            environment: nil,
            credentialProvider: { key in key == "cred:cred-bearer" ? "from-provider" : nil },
            credentials: table
        )
        XCTAssertEqual(preparation.headerValue(for: "X-Token"), "from-provider")
        XCTAssertTrue(preparation.unresolved.isEmpty)
    }

    func testPrepareCredentialPlaceholderInURLBodyAndQuery() throws {
        let table = CredentialTable([bearerCredential(token: "tok-url")])
        var request = APIRequest(method: .post, url: "https://api.test/{{cred:cred-bearer}}")
        request.queryItems = [KeyValueItem(key: "t", value: "{{cred:cred-bearer}}")]
        request.body = .rawJSON("{\"token\":\"{{cred:cred-bearer}}\"}")
        let preparation = try RequestPreparer.prepare(request, environment: nil, credentials: table)
        XCTAssertEqual(preparation.url.path, "/tok-url")
        XCTAssertEqual(preparation.url.query, "t=tok-url")
        XCTAssertEqual(preparation.body.map { String(decoding: $0, as: UTF8.self) }, "{\"token\":\"tok-url\"}")
        XCTAssertTrue(preparation.unresolved.isEmpty)
    }

    func testPrepareMissingCredentialPlaceholderAndAuthAreSeparatelyDeduped() throws {
        let request = APIRequest(
            method: .get,
            url: "https://api.test/{{cred:cred-missing}}",
            headers: [KeyValueItem(key: "X-A", value: "{{cred:cred-missing}}")],
            auth: .credentialRef("cred-missing")
        )
        let preparation = try RequestPreparer.prepare(request, environment: nil, credentials: CredentialTable())
        XCTAssertEqual(preparation.unresolvedCredentials, ["cred-missing"], "占位符与认证引用同一个 id 只记一次")
        XCTAssertEqual(preparation.headerValue(for: "X-A"), "{{cred:cred-missing}}", "未解析的占位符原样保留")
    }

    func testPrepareBodyEncoderStillSeesCredentialPlaceholderThroughResolver() throws {
        let request = APIRequest(
            method: .post,
            url: "https://api.test/form",
            body: .formUrlEncoded([KeyValueItem(key: "token", value: "{{cred:cred-bearer}}")])
        )
        let table = CredentialTable([bearerCredential(token: "tok-form")])
        let preparation = try RequestPreparer.prepare(request, environment: nil, credentials: table)
        XCTAssertEqual(preparation.body.map { String(decoding: $0, as: UTF8.self) }, "token=tok-form")
    }

    // MARK: - diagnose 集成

    func testDiagnoseReportsMissingAuthCredentialAndPlaceholder() {
        let table = CredentialTable([bearerCredential()])
        let missingAuth = APIRequest(method: .get, url: "https://api.test/a", auth: .credentialRef("cred-missing"))
        XCTAssertEqual(
            RequestPreparer.diagnose(missingAuth, environment: nil, credentials: table),
            UnresolvedPlaceholders(credentials: ["cred-missing"])
        )
        XCTAssertEqual(
            RequestPreparer.diagnose(missingAuth, environment: nil, credentials: nil).credentials,
            ["cred-missing"]
        )
        let okAuth = APIRequest(method: .get, url: "https://api.test/a", auth: .credentialRef("cred-bearer"))
        XCTAssertTrue(RequestPreparer.diagnose(okAuth, environment: nil, credentials: table).isEmpty)

        let placeholder = APIRequest(
            method: .get,
            url: "https://api.test/{{cred:cred-bearer}}",
            headers: [KeyValueItem(key: "X-T", value: "{{cred:cred-nope}}")]
        )
        let diagnosed = RequestPreparer.diagnose(placeholder, environment: nil, credentials: table)
        XCTAssertEqual(diagnosed.variables, [])
        XCTAssertEqual(diagnosed.credentials, ["cred-nope"])
        XCTAssertEqual(diagnosed.hint, "未解析凭证：cred-nope")
    }

    // MARK: - HTTPClient 集成（MockURLProtocol）

    func testHTTPClientSendInjectsBearerHeader() async throws {
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{}".utf8)))
        let client = HTTPClient(configuration: MockURLProtocol.makeConfiguration())
        let request = APIRequest(method: .get, url: "https://api.test/secure", auth: .credentialRef("cred-bearer"))
        _ = try await client.send(request, timeout: 10, credentials: CredentialTable([bearerCredential(token: "tok-wire")]))

        let sent = try XCTUnwrap(MockURLProtocol.requests.last)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer tok-wire")
        XCTAssertEqual(sent.url?.absoluteString, "https://api.test/secure")
    }

    func testHTTPClientSendInjectsAPIKeyQueryParameter() async throws {
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: [:], body: Data()))
        let client = HTTPClient(configuration: MockURLProtocol.makeConfiguration())
        let request = APIRequest(
            method: .get,
            url: "https://api.test/secure?keep=1",
            auth: .credentialRef("cred-apikey")
        )
        _ = try await client.send(
            request,
            timeout: 10,
            credentials: CredentialTable([apiKeyCredential(key: "wire-key", queryParamName: "api_key")])
        )

        let sent = try XCTUnwrap(MockURLProtocol.requests.last)
        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(sent.url), resolvingAgainstBaseURL: false))
        let items = components.queryItems ?? []
        XCTAssertEqual(items.map(\.name), ["keep", "api_key"])
        XCTAssertEqual(items.last?.value, "wire-key")
        XCTAssertNil(sent.value(forHTTPHeaderField: "Authorization"))
    }

    func testHTTPClientSendPreparedFromVaultSendsBasicAuth() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-vault-http-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let vault = CredentialVault(directoryURL: dir, keyProvider: InMemoryMasterKeyProvider())
        let credential = basicCredential(username: "vault-user", password: "vault-pw")
        try vault.save(credential)
        let request = APIRequest(method: .post, url: "https://api.test/basic", auth: .credentialRef(credential.id))

        MockURLProtocol.reset(stub: .init(statusCode: 201, headers: [:], body: Data("ok".utf8)))
        let client = HTTPClient(configuration: MockURLProtocol.makeConfiguration())
        let preparation = try RequestPreparer.prepare(request, environment: nil, credentials: vault)
        let response = try await client.send(preparation, timeout: 10)

        XCTAssertEqual(response.statusCode, 201)
        let sent = try XCTUnwrap(MockURLProtocol.requests.last)
        XCTAssertEqual(
            sent.value(forHTTPHeaderField: "Authorization"),
            "Basic " + Data("vault-user:vault-pw".utf8).base64EncodedString()
        )
    }

    func testHTTPClientSendWithNoCredentialStillSendsWithoutAuthorization() async throws {
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: [:], body: Data()))
        let client = HTTPClient(configuration: MockURLProtocol.makeConfiguration())
        let request = APIRequest(method: .get, url: "https://api.test/open", auth: .credentialRef("cred-gone"))
        _ = try await client.send(request, timeout: 10, credentials: CredentialTable())

        let sent = try XCTUnwrap(MockURLProtocol.requests.last)
        XCTAssertNil(sent.value(forHTTPHeaderField: "Authorization"), "凭证缺失不拦发送、也不带错头")
    }
}

private extension RequestPreparation {
    /// 未解析凭证的提示（`UnresolvedPlaceholders.hint` 的拆句）。
    var resolvedUnresolvedHint: String? {
        UnresolvedPlaceholders(variables: unresolvedVariables, credentials: unresolvedCredentials).hint
    }
}
