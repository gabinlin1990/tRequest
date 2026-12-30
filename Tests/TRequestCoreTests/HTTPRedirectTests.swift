import XCTest
@testable import TRequestCore

/// 重定向策略（`HTTPRedirectPolicy`）的真实 socket 测试：
/// `MockURLProtocol` 不会触发 `willPerformHTTPRedirection`，所以这里用本地 127.0.0.1 服务发真实的 302 + Location。
final class HTTPRedirectTests: XCTestCase {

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
            .appendingPathComponent("trequest-redirect-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratchDirectories.append(url)
        return url
    }

    // 注：Location 使用相对路径（URLSession 按原 URL 解析），本地服务不依赖自身端口。
    private func makeRelativeRedirectServer() throws -> LocalHTTPTestServer {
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

    private func makeClient(storageDirectory: URL) -> HTTPClient {
        HTTPClient(configuration: .ephemeral, storageDirectory: storageDirectory)
    }

    func testFollowPolicyFollows302ToFinalURL() async throws {
        let scratch = makeScratchDirectory("follow")
        let server = try makeRelativeRedirectServer()
        server.start()
        defer { server.stop() }

        let response = try await makeClient(storageDirectory: scratch).send(
            APIRequest(method: .get, url: server.baseURL + "/start"),
            timeout: 10,
            redirectPolicy: HTTPRedirectPolicy.follow
        )

        XCTAssertEqual(response.statusCode, 200, "跟随 302 后应拿到目标 200")
        XCTAssertEqual(response.bodyText(), "arrived")
        XCTAssertEqual(response.finalURL?.path, "/final", "finalURL 应是重定向目标")
        XCTAssertEqual(response.finalURL?.absoluteString, server.baseURL + "/final")
        XCTAssertEqual(server.requests.map(\.path), ["/start", "/final"], "应先后请求原地址和目标地址")
    }

    func testFollowIsTheDefaultPolicy() async throws {
        let scratch = makeScratchDirectory("default-follow")
        let server = try makeRelativeRedirectServer()
        server.start()
        defer { server.stop() }

        let response = try await makeClient(storageDirectory: scratch).send(
            APIRequest(method: .get, url: server.baseURL + "/start"),
            timeout: 10
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "arrived")
        XCTAssertEqual(response.finalURL?.path, "/final")
    }

    func testNonePolicyReturns302WithoutFollowing() async throws {
        let scratch = makeScratchDirectory("none")
        let server = try makeRelativeRedirectServer()
        server.start()
        defer { server.stop() }

        let response = try await makeClient(storageDirectory: scratch).send(
            APIRequest(method: .get, url: server.baseURL + "/start"),
            timeout: 10,
            redirectPolicy: HTTPRedirectPolicy.none
        )

        XCTAssertEqual(response.statusCode, 302, "不跟随时应把 302 原样交回")
        XCTAssertEqual(response.bodyText(), "moved")
        let location = response.headers.first { $0.key.caseInsensitiveCompare("Location") == .orderedSame }?.value
        XCTAssertEqual(location, "/final", "3xx 响应的 Location 头应保留")
        XCTAssertEqual(response.finalURL?.path, "/start", "不跟随时 finalURL 仍是原地址")
        XCTAssertEqual(server.requests.map(\.path), ["/start"], "不跟随时只应请求原地址")
    }

    func testInstancePolicyIsUsedWhenRequestDoesNotOverride() async throws {
        let scratch = makeScratchDirectory("instance-policy")
        let server = try makeRelativeRedirectServer()
        server.start()
        defer { server.stop() }

        let client = HTTPClient(configuration: .ephemeral, redirectPolicy: HTTPRedirectPolicy.none, storageDirectory: scratch)
        let response = try await client.send(
            APIRequest(method: .get, url: server.baseURL + "/start"),
            timeout: 10
        )
        XCTAssertEqual(response.statusCode, 302, "请求没传 redirectPolicy 时用实例默认策略（.none）")
        XCTAssertEqual(server.requests.map(\.path), ["/start"])
    }

    func testRedirectToAbsoluteLocationAlsoWorks() async throws {
        let scratch = makeScratchDirectory("absolute")
        var server: LocalHTTPTestServer?
        let created = try LocalHTTPTestServer { request in
            switch request.path {
            case "/start":
                let base = request.headers["host"].map { "http://\($0)" } ?? ""
                return LocalHTTPTestServer.Response(
                    status: 302,
                    headers: ["Location": base + "/final"],
                    body: Data()
                )
            case "/final":
                return LocalHTTPTestServer.Response(status: 200, body: Data("arrived".utf8))
            default:
                return LocalHTTPTestServer.Response(status: 404, body: Data())
            }
        }
        server = created
        created.start()
        defer { server?.stop() }

        let response = try await makeClient(storageDirectory: scratch).send(
            APIRequest(method: .get, url: created.baseURL + "/start"),
            timeout: 10,
            redirectPolicy: HTTPRedirectPolicy.follow
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "arrived")
        XCTAssertEqual(response.finalURL?.path, "/final")
        XCTAssertEqual(created.requests.map(\.path), ["/start", "/final"])
    }

    // MARK: - L2：重定向安全（纯逻辑）

    private func makeRedirectRequest(url: String, headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    func testRedirectOriginNormalizesDefaultPortsAndCase() {
        XCTAssertEqual(
            HTTPRedirectSecurity.Origin(url: URL(string: "http://Example.COM:80/a")),
            HTTPRedirectSecurity.Origin(url: URL(string: "http://example.com/b"))
        )
        XCTAssertEqual(
            HTTPRedirectSecurity.Origin(url: URL(string: "https://example.com/a")),
            HTTPRedirectSecurity.Origin(url: URL(string: "https://example.com:443/a"))
        )
        XCTAssertNotEqual(
            HTTPRedirectSecurity.Origin(url: URL(string: "https://example.com/a")),
            HTTPRedirectSecurity.Origin(url: URL(string: "http://example.com/a")),
            "https → http 降级算跨 origin"
        )
        XCTAssertNotEqual(
            HTTPRedirectSecurity.Origin(url: URL(string: "http://example.com:8080/a")),
            HTTPRedirectSecurity.Origin(url: URL(string: "http://example.com/a")),
            "端口不同算跨 origin"
        )
        XCTAssertNil(HTTPRedirectSecurity.Origin(url: nil))
    }

    func testSameOriginRedirectKeepsCredentials() {
        let origin = HTTPRedirectSecurity.Origin(url: URL(string: "https://api.test:8443/start"))
        let request = makeRedirectRequest(
            url: "https://api.test:8443/next",
            headers: ["Authorization": "Bearer t", "Cookie": "sid=1", "Proxy-Authorization": "Basic p", "X-Trace": "x"]
        )
        let result = HTTPRedirectSecurity.sanitizedRedirect(request, from: origin)
        XCTAssertEqual(result?.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        XCTAssertEqual(result?.value(forHTTPHeaderField: "Cookie"), "sid=1")
        XCTAssertEqual(result?.value(forHTTPHeaderField: "Proxy-Authorization"), "Basic p")
        XCTAssertEqual(result?.value(forHTTPHeaderField: "X-Trace"), "x")
    }

    func testSameOriginRedirectRestoresCredentialHeadersDroppedByURLSession() {
        let origin = HTTPRedirectSecurity.Origin(url: URL(string: "https://api.test/start"))
        // URLSession 会给出去掉 Authorization 的重定向请求；同源时应按初始请求补回
        let stripped = makeRedirectRequest(url: "https://api.test/next", headers: ["X-Trace": "x"])
        let restored = HTTPRedirectSecurity.sanitizedRedirect(
            stripped,
            from: origin,
            originalCredentialHeaders: ["Authorization": "Bearer t"]
        )
        XCTAssertEqual(restored?.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        XCTAssertEqual(restored?.value(forHTTPHeaderField: "X-Trace"), "x")

        // 跨 origin 时绝不补回
        let cross = makeRedirectRequest(url: "https://evil.test/next", headers: ["X-Trace": "x"])
        let strippedCross = HTTPRedirectSecurity.sanitizedRedirect(
            cross,
            from: origin,
            originalCredentialHeaders: ["Authorization": "Bearer t"]
        )
        XCTAssertNil(strippedCross?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(strippedCross?.value(forHTTPHeaderField: "X-Trace"), "x")
    }

    func testCrossOriginRedirectStripsCredentials() {
        let origin = HTTPRedirectSecurity.Origin(url: URL(string: "https://api.test/start"))
        for target in [
            "https://evil.test/next",             // 换 host
            "https://api.test:8443/next",         // 换端口
            "http://api.test/next",               // https 降级成 http
            "http://evil.test/next"
        ] {
            let request = makeRedirectRequest(
                url: target,
                headers: ["Authorization": "Bearer t", "Cookie": "sid=1", "Proxy-Authorization": "Basic p", "X-Trace": "x"]
            )
            guard let result = HTTPRedirectSecurity.sanitizedRedirect(request, from: origin) else {
                XCTFail("http/https 重定向应继续跟随：\(target)")
                continue
            }
            XCTAssertNil(result.value(forHTTPHeaderField: "Authorization"), "跨 origin 剥离 Authorization：\(target)")
            XCTAssertNil(result.value(forHTTPHeaderField: "Cookie"), "跨 origin 剥离 Cookie：\(target)")
            XCTAssertNil(result.value(forHTTPHeaderField: "Proxy-Authorization"), "跨 origin 剥离 Proxy-Authorization：\(target)")
            XCTAssertEqual(result.value(forHTTPHeaderField: "X-Trace"), "x", "非凭据头保留：\(target)")
        }
    }

    func testRedirectToNonHTTPSchemeIsNotFollowed() {
        let origin = HTTPRedirectSecurity.Origin(url: URL(string: "https://api.test/start"))
        let request = makeRedirectRequest(url: "file:///etc/passwd", headers: ["Authorization": "Bearer t"])
        XCTAssertNil(HTTPRedirectSecurity.sanitizedRedirect(request, from: origin), "file:// 重定向一律不跟随")
        XCTAssertNil(HTTPRedirectSecurity.sanitizedRedirect(makeRedirectRequest(url: "ftp://api.test/x", headers: [:]), from: origin))
        XCTAssertNil(HTTPRedirectSecurity.sanitizedRedirect(makeRedirectRequest(url: "gopher://api.test/x", headers: [:]), from: origin))
    }

    func testMissingInitialOriginStripsCredentialsConservatively() {
        let request = makeRedirectRequest(url: "https://api.test/next", headers: ["Authorization": "Bearer t", "X-Trace": "x"])
        let result = HTTPRedirectSecurity.sanitizedRedirect(request, from: nil)
        XCTAssertNil(result?.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(result?.value(forHTTPHeaderField: "X-Trace"), "x")
    }

    // MARK: - L2：重定向安全（真实 socket）

    func testSameOriginRedirectKeepsAuthorizationHeader() async throws {
        let scratch = makeScratchDirectory("same-origin-auth")
        let server = try makeRelativeRedirectServer()
        server.start()
        defer { server.stop() }

        let request = APIRequest(
            method: .get,
            url: server.baseURL + "/start",
            headers: [
                KeyValueItem(key: "Authorization", value: "Bearer same-origin-token"),
                KeyValueItem(key: "Cookie", value: "sid=abc"),
                KeyValueItem(key: "X-Trace", value: "t-1")
            ]
        )
        let response = try await makeClient(storageDirectory: scratch).send(request, timeout: 10, redirectPolicy: HTTPRedirectPolicy.follow)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(server.requests.map(\.path), ["/start", "/final"])
        for seen in server.requests {
            XCTAssertEqual(seen.headers["authorization"], "Bearer same-origin-token", "同源重定向保留 Authorization（\(seen.path)）")
            XCTAssertEqual(seen.headers["cookie"], "sid=abc")
            XCTAssertEqual(seen.headers["x-trace"], "t-1")
        }
    }

    func testCrossOriginRedirectStripsAuthorizationAndCookieOverRealSockets() async throws {
        let scratch = makeScratchDirectory("cross-origin-auth")
        let target = try LocalHTTPTestServer { request in
            LocalHTTPTestServer.Response(status: 200, headers: ["Content-Type": "text/plain"], body: Data("second".utf8))
        }
        target.start()
        defer { target.stop() }

        let targetBase = target.baseURL
        let source = try LocalHTTPTestServer { request in
            switch request.path {
            case "/start":
                return LocalHTTPTestServer.Response(
                    status: 302,
                    headers: ["Location": targetBase + "/final", "Content-Type": "text/plain"],
                    body: Data("moved".utf8)
                )
            default:
                return LocalHTTPTestServer.Response(status: 404, body: Data())
            }
        }
        source.start()
        defer { source.stop() }

        let request = APIRequest(
            method: .get,
            url: source.baseURL + "/start",
            headers: [
                KeyValueItem(key: "Authorization", value: "Bearer cross-origin-token"),
                KeyValueItem(key: "Cookie", value: "sid=secret"),
                KeyValueItem(key: "Proxy-Authorization", value: "Basic cHJveHk="),
                KeyValueItem(key: "X-Trace", value: "t-1")
            ]
        )
        let response = try await makeClient(storageDirectory: scratch).send(request, timeout: 10, redirectPolicy: HTTPRedirectPolicy.follow)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.bodyText(), "second")
        XCTAssertEqual(source.requests.map(\.path), ["/start"])
        XCTAssertEqual(target.requests.map(\.path), ["/final"])
        let first = try XCTUnwrap(source.requests.first)
        XCTAssertEqual(first.headers["authorization"], "Bearer cross-origin-token", "初始请求照常带凭据")
        XCTAssertEqual(first.headers["cookie"], "sid=secret")
        let redirected = try XCTUnwrap(target.requests.first)
        XCTAssertNil(redirected.headers["authorization"], "跨 origin 重定向不能把 Authorization 带到新 host/端口")
        XCTAssertNil(redirected.headers["cookie"], "跨 origin 重定向不能把 Cookie 带过去")
        XCTAssertNil(redirected.headers["proxy-authorization"])
        XCTAssertEqual(redirected.headers["x-trace"], "t-1", "非凭据头保留")
    }

    func testRedirectToFileSchemeIsNotFollowed() async throws {
        let scratch = makeScratchDirectory("file-redirect")
        let server = try LocalHTTPTestServer { request in
            switch request.path {
            case "/start":
                return LocalHTTPTestServer.Response(
                    status: 302,
                    headers: ["Location": "file:///etc/passwd"],
                    body: Data("nope".utf8)
                )
            default:
                return LocalHTTPTestServer.Response(status: 404, body: Data())
            }
        }
        server.start()
        defer { server.stop() }

        do {
            let response = try await makeClient(storageDirectory: scratch).send(
                APIRequest(method: .get, url: server.baseURL + "/start"),
                timeout: 10,
                redirectPolicy: HTTPRedirectPolicy.follow
            )
            // 我们的委托对 file:// 返回 nil（不跟随）→ 3xx 原样返回
            XCTAssertEqual(response.statusCode, 302, "file:// 重定向不跟随，3xx 原样返回")
            XCTAssertNotEqual(response.bodyText(), "root:", "绝不能把 /etc/passwd 读进响应体")
        } catch {
            // 某些系统版本 URLSession 在网络层就直接拒绝跟随 file://（NSURLError -1102 等）——同样没有读到文件
            XCTAssertFalse(error.localizedDescription.contains("root:"))
        }
        XCTAssertEqual(server.requests.map(\.path), ["/start"], "只请求了原地址，没有真的发出第二个请求")
    }
}
