import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// 按顺序回放的 URLProtocol stub：每次请求弹一个预置响应（最后一个可重复用），并记下请求头。
final class AuthRetryStubURLProtocol: URLProtocol {
    struct Stub {
        var statusCode: Int = 200
        var headers: [String: String] = ["Content-Type": "application/json"]
        var body: Data = Data("{\"ok\":true}".utf8)
    }

    private static let lock = NSLock()
    private static var storedStubs: [Stub] = []
    private static var storedRequests: [(url: String, authorization: String?)] = []

    private let stateLock = NSLock()
    private var stopped = false

    static func reset(_ stubs: [Stub]) {
        lock.lock()
        storedStubs = stubs
        storedRequests = []
        lock.unlock()
    }

    static var requests: [(url: String, authorization: String?)] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    static var requestCount: Int { requests.count }

    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AuthRetryStubURLProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        AuthRetryStubURLProtocol.lock.lock()
        let index = AuthRetryStubURLProtocol.storedRequests.count
        let header = request.allHTTPHeaderFields?.first { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame }?.value
            ?? request.value(forHTTPHeaderField: "Authorization")
        AuthRetryStubURLProtocol.storedRequests.append((url: request.url?.absoluteString ?? "", authorization: header))
        let stub: Stub
        if index < AuthRetryStubURLProtocol.storedStubs.count {
            stub = AuthRetryStubURLProtocol.storedStubs[index]
        } else {
            stub = AuthRetryStubURLProtocol.storedStubs.last ?? Stub()
        }
        AuthRetryStubURLProtocol.lock.unlock()

        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: stub.statusCode,
                  httpVersion: "HTTP/1.1",
                  headerFields: stub.headers
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !stub.body.isEmpty {
            client?.urlProtocol(self, didLoad: stub.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
    }
}

/// 401 → 强制刷新 OAuth2 / 自定义 HTTP 凭证 → 重放一次（`CredentialAuthRetry` 接线）。
@MainActor
final class AuthRetryAppModelTests: XCTestCase {

    private static let testKey = Data((0..<32).map { UInt8($0) })
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
        AuthRetryStubURLProtocol.reset([])
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-auth-retry-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeModel() -> (model: AppModel, root: URL) {
        let root = makeTemporaryDirectory()
        let vaultDirectory = makeTemporaryDirectory()
        let model = AppModel()
        model.urlSessionConfiguration = AuthRetryStubURLProtocol.makeConfiguration()
        model.configureCredentialVault(directory: vaultDirectory, masterKeyProvider: InMemoryMasterKeyProvider(key: Self.testKey))
        model.credentialClock = { [fixedNow] in fixedNow }
        model.openOrCreateProject(at: root)
        return (model, root)
    }

    private func saveOAuth2Credential(_ model: AppModel, id: String = "cred-oauth", accessToken: String = "old-at") {
        let configuration = OAuth2Configuration(
            authorizationEndpoint: "https://auth.example.com/authorize",
            tokenEndpoint: "https://auth.example.com/token",
            clientID: "client-1",
            clientSecret: nil,
            redirectURI: "trequest://oauth/callback",
            scopes: [],
            clientAuthentication: .none
        )
        let token = OAuth2Token(
            accessToken: accessToken,
            refreshToken: "rt-old",
            expiresAt: fixedNow.addingTimeInterval(3600)
        )
        let credential = StoredCredential(
            id: id,
            name: "OAuth",
            kind: .oauth2,
            secret: .oauth2(OAuth2StoredState(configuration: configuration, token: token)),
            updatedAt: fixedNow
        )
        XCTAssertTrue(model.saveCredential(credential), "message=\(model.message ?? "nil")")
    }

    private func saveBearerCredential(_ model: AppModel, id: String = "cred-bearer") {
        let credential = StoredCredential(
            id: id,
            name: "Bearer",
            kind: .bearer,
            secret: .bearer(token: "static-token"),
            updatedAt: fixedNow
        )
        XCTAssertTrue(model.saveCredential(credential), "message=\(model.message ?? "nil")")
    }

    private func waitUntil(timeout: TimeInterval = 4, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func stub(_ status: Int, body: String = "{}") -> AuthRetryStubURLProtocol.Stub {
        AuthRetryStubURLProtocol.Stub(
            statusCode: status,
            headers: ["Content-Type": "application/json"],
            body: Data(body.utf8)
        )
    }

    private func sendAndWait(_ model: AppModel) async -> Bool {
        model.send()
        return await waitUntil { !model.isSending && (model.response != nil || model.responseError != nil) }
    }

    // MARK: - 用例

    func testOAuth2UnauthorizedForcesRefreshAndReplaysOnce() async throws {
        let (model, _) = makeModel()
        saveOAuth2Credential(model, accessToken: "old-at")
        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-oauth")

        AuthRetryStubURLProtocol.reset([stub(401), stub(200, body: "{\"user\":\"alice\"}")])
        let refreshCalls = AppTestCounter()
        model.credentialHTTPTransport = { request in
            refreshCalls.increment()
            let form = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            XCTAssertTrue(form.contains("grant_type=refresh_token"), form)
            XCTAssertTrue(form.contains("refresh_token=rt-old"), form)
            return CredentialEndpointResponse(statusCode: 200, body: Data(#"{"access_token":"fresh-at","expires_in":3600}"#.utf8))
        }

        let finished = await sendAndWait(model)
        XCTAssertTrue(finished)
        XCTAssertEqual(model.response?.statusCode, 200, "刷新后重放应拿到 200：\(model.responseError ?? "")")
        XCTAssertNil(model.responseError)
        XCTAssertEqual(refreshCalls.value, 1, "401 触发一次强制刷新")
        let requests = AuthRetryStubURLProtocol.requests
        XCTAssertEqual(requests.count, 2, "先 401，再重放一次")
        XCTAssertEqual(requests[0].authorization, "Bearer old-at")
        XCTAssertEqual(requests[1].authorization, "Bearer fresh-at", "重放必须带刷新后的令牌")
        XCTAssertEqual(model.historyEntries.count, 1, "只记一条历史（最终 200）")
        XCTAssertEqual(model.historyEntries.first?.statusCode, 200)
        // 刷新后的令牌写回 vault（后续发送直接用新的）
        XCTAssertEqual(model.credentialTokenStatus(id: "cred-oauth")?.expiresAt, fixedNow.addingTimeInterval(3600))
    }

    func testOAuth2StillUnauthorizedAfterRefreshStopsAtOneRetry() async {
        let (model, _) = makeModel()
        saveOAuth2Credential(model)
        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-oauth")

        AuthRetryStubURLProtocol.reset([stub(401), stub(401)])
        let refreshCalls = AppTestCounter()
        model.credentialHTTPTransport = { _ in
            refreshCalls.increment()
            return CredentialEndpointResponse(statusCode: 200, body: Data(#"{"access_token":"fresh-at","expires_in":3600}"#.utf8))
        }

        let finished = await sendAndWait(model)
        XCTAssertTrue(finished)
        XCTAssertEqual(model.response?.statusCode, 401, "重放后仍 401 就照常显示 401")
        XCTAssertEqual(AuthRetryStubURLProtocol.requestCount, 2, "最多重放一次，不循环")
        XCTAssertEqual(refreshCalls.value, 1)
        XCTAssertEqual(model.historyEntries.count, 1)
    }

    func testRefreshFailureKeepsOriginalUnauthorizedResponse() async {
        let (model, _) = makeModel()
        saveOAuth2Credential(model)
        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-oauth")

        AuthRetryStubURLProtocol.reset([stub(401)])
        model.credentialHTTPTransport = { _ in
            CredentialEndpointResponse(statusCode: 500, body: Data("nope".utf8))
        }

        let finished = await sendAndWait(model)
        XCTAssertTrue(finished)
        XCTAssertEqual(model.response?.statusCode, 401)
        XCTAssertEqual(AuthRetryStubURLProtocol.requestCount, 1, "刷新失败不重放")
        XCTAssertEqual(model.historyEntries.count, 1)
    }

    func testBearerCredentialUnauthorizedIsNotRetried() async {
        let (model, _) = makeModel()
        saveBearerCredential(model)
        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-bearer")

        AuthRetryStubURLProtocol.reset([stub(401)])
        model.credentialHTTPTransport = { _ in
            XCTFail("Basic / Bearer / API Key 凭证的 401 不刷新、不重试")
            return CredentialEndpointResponse(statusCode: 500)
        }

        let finished = await sendAndWait(model)
        XCTAssertTrue(finished)
        XCTAssertEqual(model.response?.statusCode, 401)
        XCTAssertEqual(AuthRetryStubURLProtocol.requestCount, 1)
    }

    func testUnauthorizedWithoutCredentialReferenceIsNotRetried() async {
        let (model, _) = makeModel()
        model.draftURL = "https://api.test/me"

        AuthRetryStubURLProtocol.reset([stub(401)])
        model.credentialHTTPTransport = { _ in
            XCTFail("没有用凭证的 401 不重试")
            return CredentialEndpointResponse(statusCode: 500)
        }

        let finished = await sendAndWait(model)
        XCTAssertTrue(finished)
        XCTAssertEqual(model.response?.statusCode, 401)
        XCTAssertEqual(AuthRetryStubURLProtocol.requestCount, 1)
    }

    func testUnauthorizedRetryDoesNotRerunPreRequestScript() async {
        let (model, _) = makeModel()
        saveOAuth2Credential(model)
        model.newRequest()
        model.draftURL = "https://api.test/me"
        model.draftAuth = .credentialRef("cred-oauth")
        model.draftPreRequestScript = "console.log('pre-once');"

        AuthRetryStubURLProtocol.reset([stub(401), stub(200)])
        model.credentialHTTPTransport = { _ in
            CredentialEndpointResponse(statusCode: 200, body: Data(#"{"access_token":"fresh-at","expires_in":3600}"#.utf8))
        }

        let finished = await sendAndWait(model)
        XCTAssertTrue(finished)
        XCTAssertEqual(model.response?.statusCode, 200)
        XCTAssertEqual(AuthRetryStubURLProtocol.requestCount, 2)
        XCTAssertEqual(model.executionResult?.scriptLogs, ["pre-once"], "重放沿用第一次的前置脚本结果，不重跑脚本")
    }
}

/// 线程安全计数器（credentialHTTPTransport 可能在后台线程被调）。
private final class AppTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
