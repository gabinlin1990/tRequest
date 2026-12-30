import XCTest
@testable import TRequestCore

/// OAuth2 本机回调服务：真实网络请求（127.0.0.1 随机端口）：成功回调、state 不匹配拒绝、404 继续等、超时、取消。
final class OAuth2LoopbackServerTests: XCTestCase {

    private func httpGet(_ url: URL) async throws -> (status: Int, body: String) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        return (status, String(decoding: data, as: UTF8.self))
    }

    func testLoopbackServerAcceptsCallbackWithValidState() async throws {
        let server = try OAuth2LoopbackServer(expectedState: "state-abc")
        server.start()
        XCTAssertTrue(server.redirectURI.hasPrefix("http://127.0.0.1:"))
        XCTAssertTrue(server.redirectURI.hasSuffix("/callback"))
        XCTAssertNotEqual(server.port, 0)

        let waitTask = Task { try await server.waitForAuthorizationCode(timeout: 5) }
        let callback = URL(string: "\(server.redirectURI)?code=auth%20code%2B1&state=state-abc")!
        let response = try await httpGet(callback)
        XCTAssertEqual(response.status, 200)
        XCTAssertTrue(response.body.contains("登录完成"), "返回简单 HTML 页面")

        let code = try await waitTask.value
        XCTAssertEqual(code, "auth code+1")
    }

    func testLoopbackServerRejectsStateMismatch() async throws {
        let server = try OAuth2LoopbackServer(expectedState: "expected-state")
        server.start()
        let waitTask = Task { try await server.waitForAuthorizationCode(timeout: 5) }
        let callback = URL(string: "\(server.redirectURI)?code=code-1&state=wrong-state")!
        let response = try await httpGet(callback)
        XCTAssertEqual(response.status, 400)
        do {
            _ = try await waitTask.value
            XCTFail("应抛 stateMismatch")
        } catch let error as OAuth2Error {
            XCTAssertEqual(error, .stateMismatch)
        }
    }

    func testLoopbackServerIgnoresUnknownPathsThenAcceptsCallback() async throws {
        let server = try OAuth2LoopbackServer(expectedState: "s1")
        server.start()
        let waitTask = Task { try await server.waitForAuthorizationCode(timeout: 5) }
        let favicon = URL(string: "http://127.0.0.1:\(server.port)/favicon.ico")!
        let notFound = try await httpGet(favicon)
        XCTAssertEqual(notFound.status, 404)
        let callback = URL(string: "\(server.redirectURI)?code=after-404&state=s1")!
        let ok = try await httpGet(callback)
        XCTAssertEqual(ok.status, 200)
        let code = try await waitTask.value
        XCTAssertEqual(code, "after-404")
    }

    func testLoopbackServerTimesOut() async throws {
        let server = try OAuth2LoopbackServer(expectedState: "s-timeout")
        server.start()
        do {
            _ = try await server.waitForAuthorizationCode(timeout: 0.2)
            XCTFail("应超时")
        } catch let error as OAuth2Error {
            XCTAssertEqual(error, .timedOut)
        }
    }

    func testLoopbackServerCancel() async throws {
        let server = try OAuth2LoopbackServer(expectedState: "s-cancel")
        server.start()
        let waitTask = Task { try await server.waitForAuthorizationCode(timeout: 5) }
        try await Task.sleep(nanoseconds: 100_000_000)
        server.cancel()
        do {
            _ = try await waitTask.value
            XCTFail("应取消")
        } catch let error as OAuth2Error {
            XCTAssertEqual(error, .cancelled)
        }
    }
}
