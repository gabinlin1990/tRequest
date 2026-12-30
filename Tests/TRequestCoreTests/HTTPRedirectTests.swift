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
        XCTAssertEqual(response.bodyText, "arrived")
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
        XCTAssertEqual(response.bodyText, "arrived")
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
        XCTAssertEqual(response.bodyText, "moved")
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
        XCTAssertEqual(response.bodyText, "arrived")
        XCTAssertEqual(response.finalURL?.path, "/final")
        XCTAssertEqual(created.requests.map(\.path), ["/start", "/final"])
    }
}
