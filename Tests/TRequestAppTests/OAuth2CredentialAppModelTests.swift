import XCTest
import TRequestCore
@testable import TRequestApp

/// 线程安全单值盒（App 单测用）。
private final class AppTestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// AppModel 的 OAuth2 / 自定义 HTTP 凭证接线：保存进 vault + refs（无明文）、授权流程（注入假回调 + 假 HTTP 传输，
/// 不起 ASWebAuthenticationSession、不发网络）、state 不匹配、换取失败、刷新、清除令牌、自定义 HTTP 测试获取。
@MainActor
final class OAuth2CredentialAppModelTests: XCTestCase {

    private static let testKey = Data((0..<32).map { UInt8($0) })
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-oauth-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeModel() -> (model: AppModel, root: URL, vaultDirectory: URL) {
        let root = makeTemporaryDirectory()
        let vaultDirectory = makeTemporaryDirectory()
        let model = AppModel()
        model.configureCredentialVault(directory: vaultDirectory, masterKeyProvider: InMemoryMasterKeyProvider(key: Self.testKey))
        model.credentialClock = { [fixedNow] in fixedNow }
        model.openOrCreateProject(at: root)
        return (model, root, vaultDirectory)
    }

    private func oauthConfig(secret: String? = "client-secret-明文") -> OAuth2Configuration {
        OAuth2Configuration(
            authorizationEndpoint: "https://auth.example.com/authorize?prompt=login",
            tokenEndpoint: "https://auth.example.com/token",
            clientID: "client-1",
            clientSecret: secret,
            redirectURI: "trequest://oauth/callback",
            scopes: ["openid", "profile"],
            clientAuthentication: .clientSecretPost
        )
    }

    private func oauthCredential(
        id: String = "cred-oauth",
        token: OAuth2Token? = nil
    ) -> StoredCredential {
        StoredCredential(
            id: id,
            name: "OAuth 登录",
            kind: .oauth2,
            secret: .oauth2(OAuth2StoredState(configuration: oauthConfig(), token: token)),
            updatedAt: fixedNow
        )
    }

    private func customConfig(expiresInPath: String? = "$.data.expires_in") -> CustomHTTPCredentialConfig {
        CustomHTTPCredentialConfig(
            endpoint: "http://127.0.0.1:4321/sso/token",
            method: .post,
            headers: [CustomHTTPKeyValue(name: "X-User", value: "{{username}}")],
            body: #"{"user":"{{username}}"}"#,
            variables: [CustomHTTPKeyValue(name: "username", value: "alice")],
            tokenJSONPath: "$.data.token",
            expiresInJSONPath: expiresInPath
        )
    }

    private func customCredential(id: String = "cred-custom", cached: CustomHTTPCachedToken? = nil) -> StoredCredential {
        StoredCredential(
            id: id,
            name: "本地 SSO",
            kind: .customHTTP,
            secret: .customHTTP(CustomHTTPStoredState(configuration: customConfig(), cachedToken: cached)),
            updatedAt: fixedNow
        )
    }

    // MARK: - 保存 / 状态

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testSaveOAuth2CredentialWritesVaultAndRefsWithoutSecrets() throws {
        let (model, root, vaultDir) = makeModel()
        let token = OAuth2Token(accessToken: "at-secret-明文-111", refreshToken: "rt-secret-明文-222", expiresAt: fixedNow.addingTimeInterval(3600))
        XCTAssertTrue(model.saveCredential(oauthCredential(token: token)))

        let vaultText = try String(contentsOf: vaultDir.appendingPathComponent("credentials.json"), encoding: .utf8)
        XCTAssertFalse(vaultText.contains("client-secret-明文"))
        XCTAssertFalse(vaultText.contains("at-secret-明文-111"))
        XCTAssertFalse(vaultText.contains("rt-secret-明文-222"))
        let refsText = try String(contentsOf: root.appendingPathComponent("credentials/refs.json"), encoding: .utf8)
        XCTAssertFalse(refsText.contains("client-secret-明文"))
        XCTAssertFalse(refsText.contains("at-secret-明文-111"))
        XCTAssertTrue(refsText.contains("cred-oauth"))
        XCTAssertEqual(model.credentialSummaries.map(\.kind), [.oauth2])

        let status = try XCTUnwrap(model.credentialTokenStatus(id: "cred-oauth"))
        XCTAssertTrue(status.hasToken)
        XCTAssertTrue(status.hasRefreshToken)
        XCTAssertFalse(status.isExpired)
        XCTAssertEqual(status.expiresAt, fixedNow.addingTimeInterval(3600))

        // 预置草稿：认证注入用 Bearer
        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-oauth")
        let preparation = try model.preparedDraft()
        XCTAssertEqual(preparation.headerValue(for: "Authorization"), "Bearer at-secret-明文-111")
        XCTAssertTrue(preparation.unresolved.isEmpty)
    }

    // MARK: - 授权流程（注入假回调 + 假 HTTP）

    func testAuthorizeOAuth2CredentialExchangesCodeAndStoresToken() async throws {
        let (model, _, vaultDir) = makeModel()
        XCTAssertTrue(model.saveCredential(oauthCredential()))

        let capturedAuthURL = AppTestBox<URL?>(nil)
        let capturedScheme = AppTestBox<String?>(nil)
        let capturedTokenRequest = AppTestBox<URLRequest?>(nil)
        model.oauth2AuthorizeHandler = { url, scheme in
            capturedAuthURL.set(url)
            capturedScheme.set(scheme)
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let state = components?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "trequest://oauth/callback?code=auth-code-1&state=\(state)")!
        }
        model.credentialHTTPTransport = { request in
            capturedTokenRequest.set(request)
            return CredentialEndpointResponse(
                statusCode: 200,
                body: Data(#"{"access_token":"at-flow","refresh_token":"rt-flow","expires_in":1800,"token_type":"Bearer"}"#.utf8)
            )
        }

        let ok = await model.authorizeOAuth2Credential(id: "cred-oauth")
        XCTAssertTrue(ok, "message=\(model.message ?? "nil")")
        XCTAssertTrue(model.message?.contains("授权成功") == true)

        let authURL = try XCTUnwrap(capturedAuthURL.get())
        XCTAssertEqual(capturedScheme.get(), "trequest")
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: authURL, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["response_type"], "code")
        XCTAssertEqual(query["client_id"], "client-1")
        XCTAssertEqual(query["redirect_uri"], "trequest://oauth/callback")
        XCTAssertEqual(query["scope"], "openid profile")
        XCTAssertEqual(query["code_challenge_method"], "S256")
        XCTAssertEqual(query["prompt"], "login")
        let challenge = try XCTUnwrap(query["code_challenge"])
        XCTAssertFalse(query["state"]?.isEmpty ?? true)

        // token 请求：表单里带 code + code_verifier；code_verifier 的 S256 challenge 与授权 URL 里的 code_challenge 一致
        let tokenRequest = try XCTUnwrap(capturedTokenRequest.get())
        XCTAssertEqual(tokenRequest.url?.absoluteString, "https://auth.example.com/token")
        let bodyText = String(decoding: tokenRequest.httpBody ?? Data(), as: UTF8.self)
        var form: [String: String] = [:]
        for pair in bodyText.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            form[String(parts[0]).removingPercentEncoding ?? ""] = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? "") : ""
        }
        XCTAssertEqual(form["grant_type"], "authorization_code")
        XCTAssertEqual(form["code"], "auth-code-1")
        XCTAssertEqual(form["client_id"], "client-1")
        XCTAssertEqual(form["client_secret"], "client-secret-明文")
        let verifier = try XCTUnwrap(form["code_verifier"])
        XCTAssertTrue(OAuth2PKCE.isValidCodeVerifier(verifier))
        XCTAssertEqual(OAuth2PKCE.challenge(for: verifier), challenge)

        // 令牌已写入 vault（密文，无明文）
        let text = try String(contentsOf: vaultDir.appendingPathComponent("credentials.json"), encoding: .utf8)
        XCTAssertFalse(text.contains("at-flow"))
        XCTAssertFalse(text.contains("rt-flow"))
        let status = try XCTUnwrap(model.credentialTokenStatus(id: "cred-oauth"))
        XCTAssertTrue(status.hasToken)
        XCTAssertTrue(status.hasRefreshToken)
        XCTAssertEqual(status.expiresAt, fixedNow.addingTimeInterval(1800))

        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-oauth")
        XCTAssertEqual(try model.preparedDraft().headerValue(for: "Authorization"), "Bearer at-flow")
    }

    func testAuthorizeOAuth2CredentialRejectsStateMismatchWithoutTokenRequest() async {
        let (model, _, _) = makeModel()
        XCTAssertTrue(model.saveCredential(oauthCredential()))
        let tokenRequests = AppTestBox<Int>(0)
        model.oauth2AuthorizeHandler = { _, _ in
            URL(string: "trequest://oauth/callback?code=code-1&state=wrong-state")!
        }
        model.credentialHTTPTransport = { _ in
            tokenRequests.set(tokenRequests.get() + 1)
            return CredentialEndpointResponse(statusCode: 200, body: Data(#"{"access_token":"never"}"#.utf8))
        }
        let ok = await model.authorizeOAuth2Credential(id: "cred-oauth")
        XCTAssertFalse(ok)
        XCTAssertTrue(model.message?.contains("state") == true)
        XCTAssertEqual(tokenRequests.get(), 0, "state 不匹配不换 token")
        XCTAssertEqual(model.credentialTokenStatus(id: "cred-oauth")?.hasToken, false)
    }

    func testAuthorizeOAuth2CredentialReportsTokenEndpointError() async {
        let (model, _, _) = makeModel()
        XCTAssertTrue(model.saveCredential(oauthCredential()))
        model.oauth2AuthorizeHandler = { url, _ in
            let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value ?? ""
            return URL(string: "trequest://oauth/callback?code=c&state=\(state)")!
        }
        model.credentialHTTPTransport = { _ in
            CredentialEndpointResponse(statusCode: 400, body: Data(#"{"error":"invalid_grant","error_description":"code expired"}"#.utf8))
        }
        let ok = await model.authorizeOAuth2Credential(id: "cred-oauth")
        XCTAssertFalse(ok)
        XCTAssertTrue(model.message?.contains("换取令牌失败") == true)
        XCTAssertTrue(model.message?.contains("invalid_grant") == true)
        XCTAssertEqual(model.credentialTokenStatus(id: "cred-oauth")?.hasToken, false)
    }

    func testAuthorizeOAuth2CredentialMissingCredentialFails() async {
        let (model, _, _) = makeModel()
        let ok = await model.authorizeOAuth2Credential(id: "cred-missing")
        XCTAssertFalse(ok)
        XCTAssertTrue(model.message?.contains("找不到凭证") == true)
    }

    // MARK: - 刷新 / 清除

    func testRefreshOAuth2CredentialAndClearToken() async throws {
        let (model, _, _) = makeModel()
        let expired = OAuth2Token(accessToken: "old-at", refreshToken: "rt-old", expiresAt: fixedNow.addingTimeInterval(-10))
        XCTAssertTrue(model.saveCredential(oauthCredential(token: expired)))
        XCTAssertEqual(model.credentialTokenStatus(id: "cred-oauth")?.isExpired, true)

        model.credentialHTTPTransport = { request in
            let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            XCTAssertTrue(form.contains("grant_type=refresh_token"))
            XCTAssertTrue(form.contains("refresh_token=rt-old"))
            return CredentialEndpointResponse(statusCode: 200, body: Data(#"{"access_token":"new-at","expires_in":3600}"#.utf8))
        }
        let ok = await model.refreshOAuth2Credential(id: "cred-oauth")
        XCTAssertTrue(ok, "message=\(model.message ?? "nil")")
        XCTAssertTrue(model.message?.contains("已刷新凭证") == true)
        let status = try XCTUnwrap(model.credentialTokenStatus(id: "cred-oauth"))
        XCTAssertFalse(status.isExpired)
        XCTAssertEqual(status.expiresAt, fixedNow.addingTimeInterval(3600))
        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-oauth")
        XCTAssertEqual(try model.preparedDraft().headerValue(for: "Authorization"), "Bearer new-at")

        // 清除令牌：配置保留、令牌清空
        XCTAssertTrue(model.clearCredentialToken(id: "cred-oauth"))
        XCTAssertTrue(model.message?.contains("已清除") == true)
        let cleared = try XCTUnwrap(model.credentialTokenStatus(id: "cred-oauth"))
        XCTAssertFalse(cleared.hasToken)
        guard case .oauth2(let state) = try XCTUnwrap(model.credentialForEditing(id: "cred-oauth")).secret else {
            return XCTFail("应仍是 oauth2")
        }
        XCTAssertEqual(state.configuration.authorizationEndpoint, "https://auth.example.com/authorize?prompt=login")
        XCTAssertNil(state.token)
    }

    func testRefreshOAuth2CredentialWithoutRefreshTokenFails() async {
        let (model, _, _) = makeModel()
        let expired = OAuth2Token(accessToken: "old-at", refreshToken: nil, expiresAt: fixedNow.addingTimeInterval(-10))
        XCTAssertTrue(model.saveCredential(oauthCredential(token: expired)))
        model.credentialHTTPTransport = { _ in
            XCTFail("没有 refresh_token 不该发请求")
            return CredentialEndpointResponse(statusCode: 500)
        }
        let ok = await model.refreshOAuth2Credential(id: "cred-oauth")
        XCTAssertFalse(ok)
        XCTAssertTrue(model.message?.contains("刷新令牌失败") == true)
        XCTAssertTrue(model.message?.contains("refresh_token") == true)
    }

    // MARK: - 自定义 HTTP 测试获取

    func testFetchCustomHTTPCredentialStoresTokenWithoutLeakingInMessage() async throws {
        let (model, _, vaultDir) = makeModel()
        XCTAssertTrue(model.saveCredential(customCredential()))
        let captured = AppTestBox<URLRequest?>(nil)
        model.credentialHTTPTransport = { request in
            captured.set(request)
            return CredentialEndpointResponse(
                statusCode: 200,
                body: Data(#"{"data":{"token":"custom-token-秘密-777","expires_in":600,"tenant":"t1"}}"#.utf8)
            )
        }
        let ok = await model.testFetchCustomHTTPCredential(id: "cred-custom")
        XCTAssertTrue(ok, "message=\(model.message ?? "nil")")
        let message = try XCTUnwrap(model.message)
        XCTAssertTrue(message.contains("成功"))
        XCTAssertTrue(message.contains("过期时间"))
        XCTAssertFalse(message.contains("custom-token-秘密-777"), "提示不显示 token 明文")

        let request = try XCTUnwrap(captured.get())
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:4321/sso/token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-User"), "alice")
        XCTAssertEqual(String(decoding: request.httpBody ?? Data(), as: UTF8.self), #"{"user":"alice"}"#)

        let text = try String(contentsOf: vaultDir.appendingPathComponent("credentials.json"), encoding: .utf8)
        XCTAssertFalse(text.contains("custom-token-秘密-777"))
        let status = try XCTUnwrap(model.credentialTokenStatus(id: "cred-custom"))
        XCTAssertTrue(status.hasToken)
        XCTAssertFalse(status.isExpired)
        XCTAssertEqual(status.expiresAt, fixedNow.addingTimeInterval(600))

        // 发送准备：Bearer 注入
        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-custom")
        XCTAssertEqual(try model.preparedDraft().headerValue(for: "Authorization"), "Bearer custom-token-秘密-777")
    }

    func testFetchCustomHTTPCredentialFailureKeepsMessageClean() async {
        let (model, _, _) = makeModel()
        XCTAssertTrue(model.saveCredential(customCredential()))
        model.credentialHTTPTransport = { _ in
            CredentialEndpointResponse(statusCode: 503, body: Data("secret-body-marker".utf8))
        }
        let ok = await model.testFetchCustomHTTPCredential(id: "cred-custom")
        XCTAssertFalse(ok)
        let message = model.message ?? ""
        XCTAssertTrue(message.contains("测试获取失败"))
        XCTAssertTrue(message.contains("503"))
        XCTAssertFalse(message.contains("secret-body-marker"))
        XCTAssertEqual(model.credentialTokenStatus(id: "cred-custom")?.hasToken, false)
    }
}
