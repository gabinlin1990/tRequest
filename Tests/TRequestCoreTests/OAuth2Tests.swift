import XCTest
@testable import TRequestCore

/// OAuth2 授权码 + PKCE：PKCE 向量、授权 URL 编码、exchange / refresh 表单与解析、错误响应、回调解析、过期判断、
/// vault 存取（密文无明文）、草稿校验。
final class OAuth2Tests: XCTestCase {

    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-oauth2-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func configuration(
        clientSecret: String? = "s3cr3t",
        auth: OAuth2ClientAuthentication = .clientSecretPost,
        scopes: [String] = ["openid", "profile offline"],
        extraAuth: [OAuth2Parameter] = [],
        extraToken: [OAuth2Parameter] = []
    ) -> OAuth2Configuration {
        OAuth2Configuration(
            authorizationEndpoint: "https://auth.example.com/authorize?prompt=login",
            tokenEndpoint: "https://auth.example.com/token",
            clientID: "client-123",
            clientSecret: clientSecret,
            redirectURI: "trequest://oauth/callback",
            scopes: scopes,
            extraAuthParams: extraAuth,
            extraTokenParams: extraToken,
            audience: "https://api.example.com",
            resource: "res-1",
            clientAuthentication: auth
        )
    }

    private func parseForm(_ data: Data?) -> [String: String] {
        guard let data, let text = String(data: data, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0]).removingPercentEncoding ?? String(parts[0])
            let value = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : ""
            result[name] = value
        }
        return result
    }

    // MARK: - PKCE / state

    func testPKCERFC7636TestVector() {
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        XCTAssertTrue(OAuth2PKCE.isValidCodeVerifier(verifier))
        XCTAssertEqual(OAuth2PKCE.challenge(for: verifier), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let pkce = OAuth2PKCE(codeVerifier: verifier)
        XCTAssertEqual(pkce.codeChallenge, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        XCTAssertEqual(pkce.codeChallengeMethod, "S256")
    }

    func testPKCEGenerateVerifierIsValidAndRandom() {
        let first = OAuth2PKCE.generate()
        let second = OAuth2PKCE.generate()
        XCTAssertTrue(OAuth2PKCE.verifierLengthRange.contains(first.codeVerifier.count))
        XCTAssertTrue(OAuth2PKCE.isValidCodeVerifier(first.codeVerifier))
        XCTAssertNotEqual(first.codeVerifier, second.codeVerifier)
        XCTAssertEqual(first.codeChallenge, OAuth2PKCE.challenge(for: first.codeVerifier))
        XCTAssertFalse(first.codeChallenge.contains("+"))
        XCTAssertFalse(first.codeChallenge.contains("/"))
        XCTAssertFalse(first.codeChallenge.contains("="))
        // 非法 verifier：太短 / 非法字符
        XCTAssertFalse(OAuth2PKCE.isValidCodeVerifier("short"))
        XCTAssertFalse(OAuth2PKCE.isValidCodeVerifier(String(repeating: "a", count: 43) + "+"))
    }

    func testStateIsRandomURLSafe() {
        let a = OAuth2PKCE.generateState()
        let b = OAuth2PKCE.generateState()
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a.count, 43)
        XCTAssertTrue(a.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || v == 45 || v == 95
        })
    }

    // MARK: - 授权 URL

    func testAuthorizationURLPreservesExistingQueryAndEncodesCorrectly() throws {
        let config = configuration(
            scopes: ["openid", "profile offline"],
            extraAuth: [OAuth2Parameter(name: "access_type", value: "offline"),
                        OAuth2Parameter(name: "custom", value: "a b+c&d=e")]
        )
        let pkce = OAuth2PKCE(codeVerifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        let url = try OAuth2Client.authorizationURL(configuration: config, codeChallenge: pkce.codeChallenge, state: "state-xyz")
        let absolute = url.absoluteString

        // 已有 query 保留在前
        XCTAssertTrue(absolute.hasPrefix("https://auth.example.com/authorize?prompt=login&response_type=code&client_id=client-123"))
        // 空格、冒号、斜杠、加号都严格 percent-encode
        XCTAssertTrue(absolute.contains("redirect_uri=trequest%3A%2F%2Foauth%2Fcallback"))
        XCTAssertTrue(absolute.contains("scope=openid%20profile%20offline"))
        XCTAssertTrue(absolute.contains("state=state-xyz"))
        XCTAssertTrue(absolute.contains("code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"))
        XCTAssertTrue(absolute.contains("code_challenge_method=S256"))
        XCTAssertTrue(absolute.contains("audience=https%3A%2F%2Fapi.example.com"))
        XCTAssertTrue(absolute.contains("resource=res-1"))
        XCTAssertTrue(absolute.contains("custom=a%20b%2Bc%26d%3De"))
        XCTAssertFalse(absolute.contains("+"))

        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        var items: [String: String] = [:]
        for item in components.queryItems ?? [] where items[item.name] == nil {
            items[item.name] = item.value ?? ""
        }
        XCTAssertEqual(items["scope"], "openid profile offline")
        XCTAssertEqual(items["redirect_uri"], "trequest://oauth/callback")
        XCTAssertEqual(items["custom"], "a b+c&d=e")
        XCTAssertEqual(items["prompt"], "login")
        XCTAssertEqual(items["access_type"], "offline")
    }

    func testAuthorizationURLUsesExplicitRedirectOverrideAndRejectsBadScheme() throws {
        let config = configuration(scopes: [])
        let url = try OAuth2Client.authorizationURL(
            configuration: config,
            codeChallenge: "challenge",
            state: "s",
            redirectURI: "http://127.0.0.1:5555/callback"
        )
        XCTAssertTrue(url.absoluteString.contains("redirect_uri=http%3A%2F%2F127.0.0.1%3A5555%2Fcallback"))
        XCTAssertFalse(url.absoluteString.contains("scope="), "空 scope 不写")

        var bad = config
        bad.authorizationEndpoint = "ftp://auth.example.com/authorize"
        XCTAssertThrowsError(try OAuth2Client.authorizationURL(configuration: bad, codeChallenge: "c", state: "s")) { error in
            XCTAssertEqual(error as? OAuth2Error, .invalidAuthorizationEndpoint)
        }
    }

    // MARK: - Exchange / refresh 请求与响应

    func testExchangeRequestClientSecretPostFormFields() throws {
        let config = configuration(
            clientSecret: "sec ret+1",
            auth: .clientSecretPost,
            extraToken: [OAuth2Parameter(name: "audience", value: "api://x")]
        )
        let request = try OAuth2Client.makeExchangeRequest(
            configuration: config,
            code: "auth code+123",
            codeVerifier: "verifier-1"
        )
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://auth.example.com/token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let form = parseForm(request.httpBody)
        XCTAssertEqual(form["grant_type"], "authorization_code")
        XCTAssertEqual(form["code"], "auth code+123")
        XCTAssertEqual(form["redirect_uri"], "trequest://oauth/callback")
        XCTAssertEqual(form["code_verifier"], "verifier-1")
        XCTAssertEqual(form["client_id"], "client-123")
        XCTAssertEqual(form["client_secret"], "sec ret+1")
        XCTAssertEqual(form["audience"], "api://x")
    }

    func testExchangeRequestClientSecretBasicUsesBasicHeader() throws {
        var config = configuration(clientSecret: "s3cr3t", auth: .clientSecretBasic)
        config.clientID = "client-123"
        let request = try OAuth2Client.makeExchangeRequest(configuration: config, code: "c", codeVerifier: "v")
        let header = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertTrue(header.hasPrefix("Basic "))
        let decoded = String(decoding: Data(base64Encoded: String(header.dropFirst("Basic ".count))) ?? Data(), as: UTF8.self)
        XCTAssertEqual(decoded, "client-123:s3cr3t")
        let form = parseForm(request.httpBody)
        XCTAssertNil(form["client_secret"])
        XCTAssertNil(form["client_id"])
        XCTAssertEqual(form["grant_type"], "authorization_code")
    }

    func testExchangeRequestPublicClientOmitsSecret() throws {
        let config = configuration(clientSecret: nil, auth: .none)
        XCTAssertEqual(config.effectiveClientAuthentication, .none)
        let request = try OAuth2Client.makeExchangeRequest(configuration: config, code: "c", codeVerifier: "v")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let form = parseForm(request.httpBody)
        XCTAssertEqual(form["client_id"], "client-123")
        XCTAssertNil(form["client_secret"])
    }

    func testExchangeCodeParsesTokenResponse() async throws {
        let captured = TestCaptureBox<URLRequest?>(nil)
        let body = """
        {"access_token":"at-123","token_type":"Bearer","expires_in":3600,"refresh_token":"rt-456","scope":"openid profile"}
        """
        let client = OAuth2Client(
            transport: { request in
                captured.set(request)
                return CredentialEndpointResponse(statusCode: 200, body: Data(body.utf8))
            },
            clock: { self.fixedNow }
        )
        let token = try await client.exchangeCode(configuration: configuration(), code: "code-1", codeVerifier: "verifier-1")
        XCTAssertEqual(token.accessToken, "at-123")
        XCTAssertEqual(token.tokenType, "Bearer")
        XCTAssertEqual(token.refreshToken, "rt-456")
        XCTAssertEqual(token.scope, "openid profile")
        XCTAssertEqual(token.expiresAt, fixedNow.addingTimeInterval(3600))
        XCTAssertEqual(token.updatedAt, fixedNow)
        XCTAssertEqual(token.authorizationHeaderValue, "Bearer at-123")
        let request = try XCTUnwrap(captured.get())
        let form = parseForm(request.httpBody)
        XCTAssertEqual(form["code"], "code-1")
        XCTAssertEqual(form["code_verifier"], "verifier-1")
        XCTAssertEqual(form["grant_type"], "authorization_code")
    }

    func testTokenResponseDefaultsAndMissingAccessToken() throws {
        let minimal = try OAuth2Client.parseTokenResponse(
            statusCode: 200,
            body: Data(#"{"access_token":"only-token"}"#.utf8),
            now: fixedNow
        )
        XCTAssertEqual(minimal.tokenType, "Bearer")
        XCTAssertNil(minimal.expiresAt)
        XCTAssertNil(minimal.refreshToken)

        let stringExpires = try OAuth2Client.parseTokenResponse(
            statusCode: 200,
            body: Data(#"{"access_token":"t","expires_in":"120","token_type":"bearer"}"#.utf8),
            now: fixedNow
        )
        XCTAssertEqual(stringExpires.expiresAt, fixedNow.addingTimeInterval(120))
        XCTAssertEqual(stringExpires.tokenType, "bearer")

        XCTAssertThrowsError(try OAuth2Client.parseTokenResponse(statusCode: 200, body: Data(#"{"token_type":"Bearer"}"#.utf8), now: fixedNow)) { error in
            guard case OAuth2Error.invalidTokenResponse(let reason) = error else {
                return XCTFail("应是 invalidTokenResponse，实际 \(error)")
            }
            XCTAssertTrue(reason.contains("access_token"))
        }
    }

    func testExchangeErrorResponseParsedWithoutLeakingBody() async throws {
        let errorBody = #"{"error":"invalid_grant","error_description":"code expired; secret-body-marker"}"#
        let client = OAuth2Client(
            transport: { _ in CredentialEndpointResponse(statusCode: 400, body: Data(errorBody.utf8)) },
            clock: { self.fixedNow }
        )
        do {
            _ = try await client.exchangeCode(configuration: configuration(), code: "bad", codeVerifier: "v")
            XCTFail("应抛错")
        } catch let error as OAuth2Error {
            guard case .tokenRequestFailed(let status, let code, let description) = error else {
                return XCTFail("应是 tokenRequestFailed，实际 \(error)")
            }
            XCTAssertEqual(status, 400)
            XCTAssertEqual(code, "invalid_grant")
            XCTAssertTrue(description?.contains("code expired") == true)
            XCTAssertTrue(error.localizedDescription.contains("invalid_grant"))
        }
    }

    func testServerErrorWithoutJSONReportsStatusOnly() async throws {
        let hugeHTML = String(repeating: "<html>server-error-body</html>", count: 50)
        let client = OAuth2Client(
            transport: { _ in CredentialEndpointResponse(statusCode: 502, body: Data(hugeHTML.utf8)) },
            clock: { self.fixedNow }
        )
        do {
            _ = try await client.exchangeCode(configuration: configuration(), code: "c", codeVerifier: "v")
            XCTFail("应抛错")
        } catch let error as OAuth2Error {
            guard case .tokenRequestFailed(let status, let code, let description) = error else {
                return XCTFail("应是 tokenRequestFailed，实际 \(error)")
            }
            XCTAssertEqual(status, 502)
            XCTAssertNil(code)
            XCTAssertNil(description)
            XCTAssertFalse(error.localizedDescription.contains("server-error-body"), "不泄漏响应体")
        }
    }

    func testRefreshSendsGrantAndKeepsOldRefreshTokenWhenOmitted() async throws {
        let captured = TestCaptureBox<URLRequest?>(nil)
        let client = OAuth2Client(
            transport: { request in
                captured.set(request)
                return CredentialEndpointResponse(
                    statusCode: 200,
                    body: Data(#"{"access_token":"new-at","expires_in":600}"#.utf8)
                )
            },
            clock: { self.fixedNow }
        )
        let token = try await client.refresh(configuration: configuration(), refreshToken: "old-rt")
        XCTAssertEqual(token.accessToken, "new-at")
        XCTAssertEqual(token.refreshToken, "old-rt", "响应没给新 refresh_token 时沿用旧的")
        XCTAssertEqual(token.expiresAt, fixedNow.addingTimeInterval(600))
        let request = try XCTUnwrap(captured.get())
        let form = parseForm(request.httpBody)
        XCTAssertEqual(form["grant_type"], "refresh_token")
        XCTAssertEqual(form["refresh_token"], "old-rt")
        XCTAssertEqual(form["client_id"], "client-123")
    }

    func testTokenExpiryWithLeeway() {
        let token = OAuth2Token(accessToken: "t", expiresAt: fixedNow.addingTimeInterval(30))
        XCTAssertTrue(token.isExpired(now: fixedNow), "到期前 60 秒内算过期（提前刷新）")
        XCTAssertFalse(token.isExpired(now: fixedNow, leeway: 0))
        let later = OAuth2Token(accessToken: "t", expiresAt: fixedNow.addingTimeInterval(120))
        XCTAssertFalse(later.isExpired(now: fixedNow))
        XCTAssertTrue(later.isExpired(now: fixedNow.addingTimeInterval(61)))
        let eternal = OAuth2Token(accessToken: "t", expiresAt: nil)
        XCTAssertFalse(eternal.isExpired(now: fixedNow))
    }

    // MARK: - 回调解析

    func testCallbackParseCustomSchemeAndLoopback() throws {
        let custom = try XCTUnwrap(URL(string: "trequest://oauth/callback?code=abc%2B123&state=st-1"))
        XCTAssertEqual(try OAuth2Callback.parse(callbackURL: custom, expectedState: "st-1"), "abc+123")
        let loopback = try XCTUnwrap(URL(string: "http://127.0.0.1:51234/callback?code=xyz&state=st-1"))
        XCTAssertEqual(try OAuth2Callback.parse(callbackURL: loopback, expectedState: "st-1"), "xyz")
    }

    func testCallbackParseRejectsStateMismatchAndError() {
        let mismatch = URL(string: "trequest://oauth/callback?code=abc&state=wrong")!
        XCTAssertThrowsError(try OAuth2Callback.parse(callbackURL: mismatch, expectedState: "expected")) { error in
            XCTAssertEqual(error as? OAuth2Error, .stateMismatch)
        }
        let denied = URL(string: "trequest://oauth/callback?error=access_denied&error_description=user%20said%20no")!
        XCTAssertThrowsError(try OAuth2Callback.parse(callbackURL: denied, expectedState: "s")) { error in
            XCTAssertEqual(error as? OAuth2Error, .authorizationDenied(error: "access_denied", errorDescription: "user said no"))
        }
        let missing = URL(string: "trequest://oauth/callback?state=s")!
        XCTAssertThrowsError(try OAuth2Callback.parse(callbackURL: missing, expectedState: "s")) { error in
            XCTAssertEqual(error as? OAuth2Error, .missingAuthorizationCode)
        }
    }

    func testRedirectSchemeHelpers() {
        XCTAssertEqual(OAuth2Redirect.callbackScheme(for: "trequest://oauth/callback"), "trequest")
        XCTAssertNil(OAuth2Redirect.callbackScheme(for: "http://127.0.0.1:51234/callback"))
        XCTAssertTrue(OAuth2Redirect.isLoopbackHTTPRedirect("http://127.0.0.1:51234/callback"))
        XCTAssertTrue(OAuth2Redirect.isLoopbackHTTPRedirect("http://localhost:8080/cb"))
        XCTAssertFalse(OAuth2Redirect.isLoopbackHTTPRedirect("https://example.com/cb"))
        XCTAssertFalse(OAuth2Redirect.isLoopbackHTTPRedirect("trequest://oauth/callback"))
    }

    // MARK: - 配置校验 / 草稿 / vault

    func testConfigurationValidation() {
        XCTAssertNil(configuration().validationError)
        XCTAssertNotNil(OAuth2Configuration().validationError)
        var bad = configuration()
        bad.authorizationEndpoint = "auth.example.com/x"
        XCTAssertTrue(bad.validationError?.contains("授权端点") == true)
        bad = configuration()
        bad.tokenEndpoint = "file:///etc/passwd"
        XCTAssertTrue(bad.validationError?.contains("Token 端点") == true)
        bad = configuration()
        bad.clientID = "  "
        XCTAssertTrue(bad.validationError?.contains("Client ID") == true)
        bad = configuration(clientSecret: " ", auth: .clientSecretBasic)
        XCTAssertNil(bad.validationError, "空白 secret 按公开客户端处理")
        XCTAssertEqual(bad.effectiveClientAuthentication, .none)
        bad = configuration()
        bad.redirectURI = ""
        XCTAssertTrue(bad.validationError?.contains("Redirect URI") == true)
        let publicClient = configuration(clientSecret: nil, auth: .clientSecretPost)
        XCTAssertNil(publicClient.validationError, "没填 secret 时按公开客户端，不要求 client secret 认证一致")
        XCTAssertEqual(publicClient.effectiveClientAuthentication, .none)
    }

    func testCredentialDraftOAuth2ValidationAndMakeCredential() {
        var draft = CredentialDraft.newDraft(kind: .oauth2)
        draft.name = "SSO"
        XCTAssertNotNil(draft.validationMessage, "空 OAuth2 配置不能保存")
        draft.oauth2.configuration = configuration()
        draft.oauth2.token = OAuth2Token(accessToken: "at", refreshToken: "rt", expiresAt: fixedNow)
        XCTAssertNil(draft.validationMessage)
        let credential = draft.makeCredential(now: fixedNow)
        XCTAssertEqual(credential?.kind, .oauth2)
        guard case .oauth2(let state) = credential?.secret else {
            return XCTFail("应是 oauth2 secret")
        }
        XCTAssertEqual(state.configuration, configuration())
        XCTAssertEqual(state.token?.accessToken, "at")

        // 从已保存凭证还原草稿保留 token
        let restored = CredentialDraft(credential: credential!)
        XCTAssertEqual(restored.oauth2.token?.refreshToken, "rt")
        XCTAssertEqual(restored.oauth2.configuration.authorizationEndpoint, configuration().authorizationEndpoint)
    }

    func testVaultRoundtripOAuth2AndNoPlaintext() throws {
        let dir = makeTemporaryDirectory()
        let vault = CredentialVault(directoryURL: dir, keyProvider: InMemoryMasterKeyProvider())
        let state = OAuth2StoredState(
            configuration: configuration(clientSecret: "client-secret-明文-999"),
            token: OAuth2Token(
                accessToken: "access-token-明文-111",
                refreshToken: "refresh-token-明文-222",
                expiresAt: fixedNow,
                updatedAt: fixedNow
            )
        )
        let credential = StoredCredential(id: "cred-oauth", name: "OAuth 登录", kind: .oauth2, secret: .oauth2(state), updatedAt: fixedNow)
        try vault.save(credential)
        XCTAssertEqual(try vault.loadCredential(id: "cred-oauth"), credential)
        XCTAssertEqual(vault.snapshot().credentials.map(\.kind), [.oauth2])

        let text = try String(contentsOf: vault.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("client-secret-明文-999"))
        XCTAssertFalse(text.contains("access-token-明文-111"))
        XCTAssertFalse(text.contains("refresh-token-明文-222"))
        XCTAssertTrue(text.contains("cred-oauth"))

        // 解出来 secretValue = access token
        let loaded = try XCTUnwrap(try vault.loadCredential(id: "cred-oauth"))
        XCTAssertEqual(loaded.secretValue, "access-token-明文-111")
        XCTAssertEqual(loaded.placeholderValue, "access-token-明文-111")

        XCTAssertTrue(try vault.delete(id: "cred-oauth"))
        XCTAssertNil(try vault.loadCredential(id: "cred-oauth"))
    }
}

/// 线程安全的单值盒（测试用）。
final class TestCaptureBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
