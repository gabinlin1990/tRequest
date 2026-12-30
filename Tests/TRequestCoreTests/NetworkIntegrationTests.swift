import XCTest
@testable import TRequestCore

/// 真实 socket 验证网络设置生效：
/// 本地 HTTP 代理 stub（`LocalHTTPTestServer` 当代理，请求行是绝对 URI）→ 手动代理确实走代理、
/// 代理 407 认证挑战用配置的用户名 / 密码重发、系统默认（不设置）直连不走代理；
/// 请求级超时覆盖（慢服务）与重定向覆盖（302）走 `HTTPClient.send(APIRequest)`；
/// `SSEClient` 也吃同一套 `NetworkSettings`（代理）。
final class NetworkIntegrationTests: XCTestCase {

    private var scratchDirectories: [URL] = []

    override func tearDown() {
        for url in scratchDirectories {
            try? FileManager.default.removeItem(at: url)
        }
        scratchDirectories = []
        super.tearDown()
    }

    private func makeScratchDirectory(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-network-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratchDirectories.append(url)
        return url
    }

    private func manualProxy(port: UInt16, kind: NetworkProxyKind = .http, username: String = "", password: String? = nil) -> NetworkSettings {
        var settings = NetworkSettings()
        settings.proxy = .manual(ManualProxySettings(
            kind: kind,
            host: "127.0.0.1",
            port: Int(port),
            username: username,
            password: password
        ))
        return settings
    }

    // MARK: - 代理

    func testManualHTTPProxyRoutesRequestThroughProxy() async throws {
        let scratch = makeScratchDirectory("proxy")
        let proxy = try LocalHTTPTestServer { request in
            LocalHTTPTestServer.Response(
                status: 200,
                headers: ["Content-Type": "text/plain"],
                body: Data("via-proxy".utf8)
            )
        }
        proxy.start()
        defer { proxy.stop() }

        let client = HTTPClient(
            configuration: .ephemeral,
            storageDirectory: scratch,
            networkSettings: manualProxy(port: proxy.port)
        )
        // 目标主机是不可解析的假域：只有真的经代理（绝对 URI 请求行）才可能拿到 200。
        let response = try await client.send(
            APIRequest(method: .get, url: "http://proxy-target.invalid:8888/hello"),
            timeout: 10
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "via-proxy")
        let requests = proxy.requests
        XCTAssertEqual(requests.count, 1, "请求应发到代理")
        XCTAssertEqual(requests.first?.path, "http://proxy-target.invalid:8888/hello", "走 HTTP 代理时请求行应是绝对 URI")
    }

    func testDefaultSettingsGoDirectWithoutProxy() async throws {
        let scratch = makeScratchDirectory("direct")
        let direct = try LocalHTTPTestServer { _ in
            LocalHTTPTestServer.Response(
                status: 200,
                headers: ["Content-Type": "text/plain"],
                body: Data("direct-ok".utf8)
            )
        }
        direct.start()
        defer { direct.stop() }
        // 另一个「代理」stub：默认设置（system）下不应收到任何请求。
        let decoyProxy = try LocalHTTPTestServer { _ in
            LocalHTTPTestServer.Response(status: 500, body: Data("should-not-hit-proxy".utf8))
        }
        decoyProxy.start()
        defer { decoyProxy.stop() }

        let client = HTTPClient(configuration: .ephemeral, storageDirectory: scratch)
        let response = try await client.send(
            APIRequest(method: .get, url: direct.baseURL + "/direct"),
            timeout: 10
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "direct-ok")
        XCTAssertEqual(direct.requests.map(\.path), ["/direct"])
        XCTAssertTrue(decoyProxy.requests.isEmpty)
    }

    func testManualProxyRespondsToProxyAuthChallengeWithCredentials() async throws {
        let scratch = makeScratchDirectory("proxy-auth")
        let expected = "Basic " + Data("alice:s3cret".utf8).base64EncodedString()
        let proxy = try LocalHTTPTestServer { request in
            if request.headers["proxy-authorization"] == expected {
                return LocalHTTPTestServer.Response(
                    status: 200,
                    headers: ["Content-Type": "text/plain"],
                    body: Data("authed".utf8)
                )
            }
            return LocalHTTPTestServer.Response(
                status: 407,
                headers: ["Proxy-Authenticate": "Basic realm=\"trequest-test\""],
                body: Data("proxy auth required".utf8)
            )
        }
        proxy.start()
        defer { proxy.stop() }

        let client = HTTPClient(
            configuration: .ephemeral,
            storageDirectory: scratch,
            networkSettings: manualProxy(port: proxy.port, username: "alice", password: "s3cret")
        )
        let response = try await client.send(
            APIRequest(method: .get, url: "http://proxy-auth-target.invalid/ping"),
            timeout: 10
        )
        XCTAssertEqual(response.statusCode, 200, "带代理凭据的请求应成功（明文 HTTP 预置 Proxy-Authorization）")
        XCTAssertEqual(response.bodyText(), "authed")
        let requests = proxy.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.headers["proxy-authorization"], expected)
    }

    func testProxyAuthWithoutCredentialsFailsOrReturns407() async throws {
        let scratch = makeScratchDirectory("proxy-auth-fail")
        let proxy = try LocalHTTPTestServer { _ in
            LocalHTTPTestServer.Response(
                status: 407,
                headers: ["Proxy-Authenticate": "Basic realm=\"trequest-test\""],
                body: Data("nope".utf8)
            )
        }
        proxy.start()
        defer { proxy.stop() }

        // 没填用户名 → 不提供代理凭据：请求失败或原样拿到 407，都不能挂住或疯狂重试。
        let client = HTTPClient(
            configuration: .ephemeral,
            storageDirectory: scratch,
            networkSettings: manualProxy(port: proxy.port)
        )
        do {
            let response = try await client.send(
                APIRequest(method: .get, url: "http://proxy-auth-fail.invalid/ping"),
                timeout: 10
            )
            XCTAssertEqual(response.statusCode, 407, "没有代理凭据时把 407 原样交回")
        } catch {
            // 以错误结束也是可接受结果（不能无限重试）。
        }
        XCTAssertLessThanOrEqual(proxy.requests.count, 3, "不应无限重试 407")
    }

    // MARK: - 请求级超时覆盖

    func testRequestTimeoutOverrideTriggersTimeoutBeforeSlowResponse() async throws {
        let scratch = makeScratchDirectory("timeout")
        let server = try LocalHTTPTestServer { _ in
            Thread.sleep(forTimeInterval: 1.5)
            return LocalHTTPTestServer.Response(status: 200, body: Data("slow".utf8))
        }
        server.start()
        defer { server.stop() }

        let client = HTTPClient(configuration: .ephemeral, storageDirectory: scratch)
        // 全局超时 10 秒；请求覆盖 0.4 秒 → 应在 0.4 秒左右超时失败，而不是等到 1.5 秒拿到 200。
        let request = APIRequest(method: .get, url: server.baseURL + "/slow", timeoutOverride: 0.4)
        let started = Date()
        do {
            let response = try await client.send(request, timeout: 10)
            XCTFail("应超时，实际拿到 \(response.statusCode)")
        } catch {
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertLessThan(elapsed, 1.4, "应在覆盖的超时（0.4s）附近失败，耗时 \(elapsed)s")
            if let urlError = error as? URLError {
                XCTAssertEqual(urlError.code, .timedOut, "应是超时错误：\(urlError)")
            } else {
                XCTFail("意外错误类型：\(error)")
            }
        }
    }

    func testInvalidTimeoutOverrideFallsBackToBaseTimeout() async throws {
        let scratch = makeScratchDirectory("timeout-ignored")
        let server = try LocalHTTPTestServer { _ in
            Thread.sleep(forTimeInterval: 0.3)
            return LocalHTTPTestServer.Response(status: 200, body: Data("ok".utf8))
        }
        server.start()
        defer { server.stop() }

        let client = HTTPClient(configuration: .ephemeral, storageDirectory: scratch)
        // override = 0（非法）→ 用全局 10 秒，0.3 秒的慢响应应成功。
        let request = APIRequest(method: .get, url: server.baseURL + "/slow", timeoutOverride: 0)
        let response = try await client.send(request, timeout: 10)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "ok")
    }

    // MARK: - 请求级重定向覆盖

    private func makeRedirectServer() throws -> LocalHTTPTestServer {
        try LocalHTTPTestServer { request in
            switch request.path {
            case "/start":
                return LocalHTTPTestServer.Response(
                    status: 302,
                    headers: ["Location": "/final", "Content-Type": "text/plain"],
                    body: Data("moved".utf8)
                )
            case "/final":
                return LocalHTTPTestServer.Response(
                    status: 200,
                    headers: ["Content-Type": "text/plain"],
                    body: Data("arrived".utf8)
                )
            default:
                return LocalHTTPTestServer.Response(status: 404, body: Data("nope".utf8))
            }
        }
    }

    func testRedirectPolicyOverrideNoneReturns302() async throws {
        let scratch = makeScratchDirectory("redirect-none")
        let server = try makeRedirectServer()
        server.start()
        defer { server.stop() }

        let client = HTTPClient(configuration: .ephemeral, storageDirectory: scratch)
        let request = APIRequest(method: .get, url: server.baseURL + "/start", redirectPolicyOverride: RedirectPolicyOverride.none)
        let response = try await client.send(request, timeout: 10)
        XCTAssertEqual(response.statusCode, 302)
        XCTAssertEqual(response.bodyText(), "moved")
        XCTAssertEqual(server.requests.map(\.path), ["/start"], "覆盖为 none 时不跟随")
    }

    func testRedirectPolicyOverrideFollowOverridesClientNone() async throws {
        let scratch = makeScratchDirectory("redirect-follow")
        let server = try makeRedirectServer()
        server.start()
        defer { server.stop() }

        let client = HTTPClient(
            configuration: .ephemeral,
            redirectPolicy: HTTPRedirectPolicy.none,
            storageDirectory: scratch
        )
        let request = APIRequest(method: .get, url: server.baseURL + "/start", redirectPolicyOverride: RedirectPolicyOverride.follow)
        let response = try await client.send(request, timeout: 10)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "arrived")
        XCTAssertEqual(server.requests.map(\.path), ["/start", "/final"])
    }

    // MARK: - SSE 也使用同一套网络设置

    func testSSEClientUsesManualProxyFromNetworkSettings() async throws {
        let proxy = try LocalHTTPTestServer { request in
            guard request.path == "http://sse-target.invalid/events" else {
                return LocalHTTPTestServer.Response(status: 404, body: Data("wrong target".utf8))
            }
            return LocalHTTPTestServer.Response(
                status: 200,
                headers: ["Content-Type": "text/event-stream"],
                body: Data("event: greeting\ndata: hello\n\n".utf8)
            )
        }
        proxy.start()
        defer { proxy.stop() }

        let preparation = try RequestPreparer.prepare(
            APIRequest(method: .get, url: "http://sse-target.invalid/events"),
            variables: [:]
        )
        let client = SSEClient(configuration: .ephemeral, networkSettings: manualProxy(port: proxy.port))
        var events: [SSEEvent] = []
        var openedStatus: Int?
        for try await element in client.stream(preparation, timeout: 10) {
            switch element {
            case .opened(let info): openedStatus = info.statusCode
            case .event(let event): events.append(event)
            case .skippedEvent: break
            }
        }
        XCTAssertEqual(openedStatus, 200)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.event, "greeting")
        XCTAssertEqual(events.first?.data, "hello")
        XCTAssertEqual(proxy.requests.first?.path, "http://sse-target.invalid/events", "SSE 请求也走了手动代理")
    }
}
