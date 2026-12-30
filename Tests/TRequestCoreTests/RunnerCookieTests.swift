import XCTest
@testable import TRequestCore

/// 批量运行器（Runner）的 Cookie Jar 接线：`Runner.execute(..., cookieJar:)` 把同一个 jar 透传给每一项的
/// `HTTPClient.send(..., cookieJar:)`——前一项响应存的 cookie 后一项自动带上；不传 jar 时行为与之前一致。
/// 只用本机 `127.0.0.1` 的 `RunnerTestServer`，不连外网。
final class RunnerCookieTests: XCTestCase {

    private var servers: [RunnerTestServer] = []

    override func tearDown() {
        for server in servers {
            server.stop()
        }
        servers = []
        super.tearDown()
    }

    private func startServer(
        handler: @escaping @Sendable (RunnerTestServer.Request) -> RunnerTestServer.Response
    ) throws -> RunnerTestServer {
        let server = try RunnerTestServer(handler: handler)
        server.start()
        servers.append(server)
        return server
    }

    private func request(_ name: String, _ url: String) -> RunnerRequest {
        RunnerRequest(APIRequest(name: name, method: .get, url: url))
    }

    /// 共享 jar：第 1 项响应 `Set-Cookie` 存进 jar，第 2 项对同域名请求自动带上 `Cookie` 头。
    func testRunnerSharesCookieJarAcrossItems() async throws {
        let server = try startServer { request in
            switch request.path {
            case "/login":
                return RunnerTestServer.Response(
                    status: 200,
                    headers: ["Content-Type": "text/plain", "Set-Cookie": "sid=abc123; Path=/"],
                    body: Data("ok".utf8)
                )
            default:
                return RunnerTestServer.Response(status: 200, body: Data("ok".utf8))
            }
        }
        let jar = CookieJar()
        let report = await Runner.execute(
            requests: [
                request("login", "\(server.baseURL)/login"),
                request("me", "\(server.baseURL)/me")
            ],
            configuration: RunnerConfiguration(concurrency: 1),
            cookieJar: jar
        )

        XCTAssertEqual(report.items.map(\.status), [.passed, .passed], "两项都应成功")
        XCTAssertEqual(jar.count, 1, "响应 Set-Cookie 存进共享 jar")
        XCTAssertEqual(jar.cookies(for: "127.0.0.1").map(\.nameValue), ["sid=abc123"])

        let me = try XCTUnwrap(server.requests.first { $0.path == "/me" })
        XCTAssertEqual(me.headers["cookie"], "sid=abc123", "后一项自动带上前面响应存的 Cookie")
        let login = try XCTUnwrap(server.requests.first { $0.path == "/login" })
        XCTAssertNil(login.headers["cookie"], "jar 里还没有 cookie 时不带 Cookie 头")
    }

    /// 不传 jar（nil）：不发 jar 里的 cookie（旧行为不变；URLSession 自己的 cookie 处理另算，这里用关了自动 cookie 的配置隔离）。
    func testRunnerWithoutCookieJarDoesNotSendJarCookies() async throws {
        let server = try startServer { _ in
            RunnerTestServer.Response(status: 200, body: Data("ok".utf8))
        }
        let jar = CookieJar()
        jar.store(setCookieHeaders: ["sid=existing; Path=/"], for: URL(string: "\(server.baseURL)/")!)
        XCTAssertEqual(jar.count, 1)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        let report = await Runner.execute(
            requests: [request("echo", "\(server.baseURL)/echo")],
            configuration: RunnerConfiguration(concurrency: 1),
            client: HTTPClient(configuration: configuration)
        )

        XCTAssertEqual(report.items.map(\.status), [.passed])
        let echo = try XCTUnwrap(server.requests.first { $0.path == "/echo" })
        XCTAssertNil(echo.headers["cookie"], "没传 jar：请求不带 jar 里的 Cookie")
        XCTAssertEqual(jar.cookies(for: "127.0.0.1").map(\.nameValue), ["sid=existing"], "没传 jar：jar 不被改写")
    }
}
