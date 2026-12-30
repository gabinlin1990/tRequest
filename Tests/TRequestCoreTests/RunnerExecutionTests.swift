import XCTest
@testable import TRequestCore

/// 收集进度回调（回调在运行器内部锁内同步调用，这里再套一把锁记录）。
private final class RunnerProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [RunnerProgress] = []

    func append(_ progress: RunnerProgress) {
        lock.lock()
        values.append(progress)
        lock.unlock()
    }

    var snapshot: [RunnerProgress] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

/// 批量运行器执行：真实本地并发 HTTP 服务（127.0.0.1）验证执行、并发、取消、数据驱动、结果尺寸。
final class RunnerExecutionTests: XCTestCase {

    private var servers: [RunnerTestServer] = []
    private var scratchDirectories: [URL] = []

    override func tearDown() {
        for server in servers {
            server.stop()
        }
        servers = []
        for directory in scratchDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        scratchDirectories = []
        super.tearDown()
    }

    private func startServer(
        delay: @escaping @Sendable (RunnerTestServer.Request) -> TimeInterval = { _ in 0 },
        handler: @escaping @Sendable (RunnerTestServer.Request) -> RunnerTestServer.Response = RunnerExecutionTests.defaultHandler
    ) throws -> RunnerTestServer {
        let server = try RunnerTestServer(delay: delay, handler: handler)
        server.start()
        servers.append(server)
        return server
    }

    private func makeScratchDirectory(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-runner-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        scratchDirectories.append(url)
        return url
    }

    private static let defaultHandler: @Sendable (RunnerTestServer.Request) -> RunnerTestServer.Response = { request in
        switch request.path {
        case "/ok":
            return RunnerTestServer.Response(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":true}".utf8))
        case "/created":
            return RunnerTestServer.Response(status: 201, body: Data("{\"created\":true}".utf8))
        case "/notfound":
            return RunnerTestServer.Response(status: 404, body: Data("missing".utf8))
        case "/error":
            return RunnerTestServer.Response(status: 500, body: Data("boom".utf8))
        case "/big":
            return RunnerTestServer.Response(status: 200, body: Data(repeating: 0x41, count: 1024 * 1024))
        default:
            if request.path.hasPrefix("/status/"), let code = Int(request.path.dropFirst("/status/".count)) {
                return RunnerTestServer.Response(status: code, body: Data("{\"status\":\(code)}".utf8))
            }
            if request.path == "/json-token" {
                return RunnerTestServer.Response(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"token\":\"abc\"}".utf8))
            }
            return RunnerTestServer.Response(status: 200, body: Data("ok".utf8))
        }
    }

    private func request(
        _ name: String,
        _ url: String,
        method: HTTPMethod = .get,
        headers: [KeyValueItem] = [],
        preRequestScript: String = "",
        postResponseScript: String = "",
        assertions: [AssertionRule] = [],
        requestMode: RequestMode = .http
    ) -> RunnerRequest {
        RunnerRequest(
            APIRequest(
                name: name,
                method: method,
                url: url,
                headers: headers,
                preRequestScript: preRequestScript,
                postResponseScript: postResponseScript,
                assertions: assertions,
                requestMode: requestMode
            )
        )
    }

    // MARK: - 基本执行

    func testMixedOutcomesWithoutAssertions() async throws {
        let server = try startServer()
        let requests = [
            request("ok", "\(server.baseURL)/ok"),
            request("notfound", "\(server.baseURL)/notfound"),
            request("error", "\(server.baseURL)/error")
        ]
        let report = await Runner.execute(requests: requests, configuration: RunnerConfiguration(concurrency: 3))

        XCTAssertFalse(report.cancelled)
        XCTAssertEqual(report.schemaVersion, RunnerReport.currentSchemaVersion)
        XCTAssertEqual(report.items.map(\.index), [0, 1, 2])
        XCTAssertEqual(report.items.map(\.iterationIndex), [0, 0, 0])
        XCTAssertEqual(report.items.map(\.requestName), ["ok", "notfound", "error"])
        XCTAssertEqual(report.items.map(\.status), [.passed, .failed, .failed])

        let ok = report.items[0]
        XCTAssertEqual(ok.statusCode, 200)
        XCTAssertEqual(ok.responseByteCount, 11)
        XCTAssertNotNil(ok.durationMs)
        XCTAssertEqual(ok.method, .get)
        XCTAssertTrue(ok.url.hasPrefix(server.baseURL))
        XCTAssertTrue(ok.url.hasSuffix("/ok"))
        XCTAssertNil(ok.errorCategory)
        XCTAssertNil(ok.errorMessage)
        XCTAssertTrue(ok.success)
        XCTAssertFalse(ok.skipped)

        XCTAssertEqual(report.items[1].statusCode, 404)
        XCTAssertEqual(report.items[1].errorCategory, .status)
        XCTAssertNotNil(report.items[1].errorMessage)
        XCTAssertEqual(report.items[2].statusCode, 500)
        XCTAssertEqual(report.items[2].errorCategory, .status)

        XCTAssertEqual(report.stats.total, 3)
        XCTAssertEqual(report.stats.passed, 1)
        XCTAssertEqual(report.stats.failed, 2)
        XCTAssertEqual(report.stats.successRate, 1.0 / 3.0, accuracy: 1e-12)
        XCTAssertEqual(report.stats.statusDistribution, [200: 1, 404: 1, 500: 1])
        XCTAssertEqual(report.stats.durationSampleCount, 3)
        XCTAssertGreaterThanOrEqual(report.durationMs, 0)
    }

    func testAllRequestsFromCollectionGroupFlattened() async throws {
        let server = try startServer()
        let leaf = APIRequest(name: "List", method: .get, url: "\(server.baseURL)/ok")
        let nested = APIRequest(name: "Get", method: .get, url: "\(server.baseURL)/error")
        let group = CollectionGroup(name: "Users", items: [.request(leaf), .group(CollectionGroup(name: "Sub", items: [.request(nested)]))])
        let runnerRequests = RunnerRequest.flatten(group)
        XCTAssertEqual(runnerRequests.map(\.name), ["List", "Sub / Get"], "嵌套分组路径进名字；顶层分组名不进（与 flattenedRequests 一致）")

        let report = await Runner.execute(requests: runnerRequests, configuration: RunnerConfiguration(concurrency: 2))
        XCTAssertEqual(report.items.count, 2)
        XCTAssertEqual(Set(report.items.map(\.requestName)), Set(["List", "Sub / Get"]))
        XCTAssertEqual(report.stats.statusDistribution, [200: 1, 500: 1])
    }

    func testEmptyRequestsProducesEmptyReport() async {
        let report = await Runner.execute(requests: [], configuration: RunnerConfiguration())
        XCTAssertFalse(report.cancelled)
        XCTAssertTrue(report.items.isEmpty)
        XCTAssertEqual(report.stats.total, 0)
        XCTAssertEqual(report.stats.successRate, 0)
        XCTAssertNil(report.stats.averageDurationMs)
        XCTAssertNil(report.stats.p70DurationMs)
        XCTAssertNil(report.stats.p95DurationMs)
        XCTAssertTrue(report.stats.slowest.isEmpty)
    }

    func testDataSourceWithZeroRowsRunsZeroItems() async throws {
        let server = try startServer()
        let source = try RunnerDataSource.parseCSV("id\n")
        let report = await Runner.execute(
            requests: [request("ok", "\(server.baseURL)/ok")],
            configuration: RunnerConfiguration(),
            dataSource: source
        )
        XCTAssertTrue(report.items.isEmpty)
        XCTAssertTrue(server.requests.isEmpty)
        XCTAssertEqual(report.stats.total, 0)
    }

    // MARK: - 断言 / 脚本 / 成功定义

    func testAssertionsPassAndFailAndOverrideStatusCodeRule() async throws {
        let server = try startServer()
        let pass = request(
            "assert-pass",
            "\(server.baseURL)/ok",
            assertions: [
                AssertionRule(type: .statusEquals, status: 200),
                AssertionRule(type: .bodyContains, text: "true")
            ]
        )
        let fail = request(
            "assert-fail",
            "\(server.baseURL)/ok",
            assertions: [AssertionRule(type: .statusEquals, status: 201)]
        )
        // 状态码 500 但断言写的就是 500：断言全过算成功（断言存在时以断言为准）。
        let expected500 = request(
            "expect-500",
            "\(server.baseURL)/error",
            assertions: [AssertionRule(type: .statusEquals, status: 500)]
        )
        let report = await Runner.execute(
            requests: [pass, fail, expected500],
            configuration: RunnerConfiguration(concurrency: 3)
        )

        XCTAssertEqual(report.items.map(\.status), [.passed, .failed, .passed])
        XCTAssertEqual(report.items[0].assertions.count, 2)
        XCTAssertEqual(report.items[0].passedAssertionCount, 2)
        XCTAssertEqual(report.items[0].failedAssertionCount, 0)

        let failed = report.items[1]
        XCTAssertEqual(failed.statusCode, 200)
        XCTAssertEqual(failed.errorCategory, .assertion)
        XCTAssertEqual(failed.assertions.count, 1)
        XCTAssertEqual(failed.assertions[0].passed, false)
        XCTAssertEqual(failed.failedAssertionCount, 1)
        XCTAssertTrue(failed.errorMessage?.contains("断言未通过") ?? false)
        XCTAssertNotNil(failed.durationMs, "断言失败的项仍然有响应耗时")

        XCTAssertEqual(report.items[2].statusCode, 500)
        XCTAssertEqual(report.items[2].status, .passed)
        XCTAssertEqual(report.stats.passed, 2)
        XCTAssertEqual(report.stats.failed, 1)
        XCTAssertEqual(report.stats.statusDistribution, [200: 2, 500: 1])
    }

    func testPreRequestScriptModifiesURLAndHeaders() async throws {
        let server = try startServer()
        let req = request(
            "pre",
            "\(server.baseURL)/original",
            preRequestScript: "request.url = request.url.replace('/original', '/changed'); request.setHeader('X-Computed', 'yes');"
        )
        let report = await Runner.execute(requests: [req])
        XCTAssertEqual(report.items[0].status, .passed)
        XCTAssertEqual(report.items[0].statusCode, 200)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(server.requests[0].path, "/changed")
        XCTAssertEqual(server.requests[0].headers["x-computed"], "yes")
        XCTAssertTrue(report.items[0].url.hasSuffix("/changed"), "结果里的 URL 是前置脚本之后的最终 URL")
    }

    func testPostResponseScriptSetsContextMutationsWithoutSharing() async throws {
        let server = try startServer()
        // A 后置脚本写 context；B 用 {{shared}} 读——B 只能看到初始 context 的值，看不到 A 写的。
        let first = request(
            "setter",
            "\(server.baseURL)/json-token",
            postResponseScript: "var parsed = JSON.parse(response.body); context.set('shared', parsed.token);"
        )
        let second = request(
            "reader",
            "\(server.baseURL)/ok",
            headers: [KeyValueItem(key: "X-Token", value: "{{shared}}")]
        )
        let report = await Runner.execute(
            requests: [first, second],
            configuration: RunnerConfiguration(concurrency: 1, overrides: ["shared": "init"]),
            initialContext: ["shared": "ctx"]
        )
        XCTAssertEqual(report.items.map(\.status), [.passed, .passed])
        XCTAssertEqual(report.items[0].contextMutations, [.set(key: "shared", value: "abc")])
        XCTAssertEqual(report.items[1].contextMutations, [])
        let readerRequest = try XCTUnwrap(server.requests.first(where: { $0.path == "/ok" }))
        XCTAssertEqual(readerRequest.headers["x-token"], "init", "每项独立 context：A 写的值不传给 B")
        XCTAssertEqual(report.contextMutations, [.set(key: "shared", value: "abc")])
        XCTAssertEqual(report.items[0].requestName, "setter")
    }

    func testContextIsolationStartsWithSameInitialSnapshotUnderSequentialRun() async throws {
        let server = try startServer()
        let setter = request(
            "setter",
            "\(server.baseURL)/ok",
            preRequestScript: "context.set('fromA', '1');"
        )
        let reader = request(
            "reader",
            "\(server.baseURL)/ok",
            headers: [KeyValueItem(key: "X-From-A", value: "{{fromA}}")]
        )
        let report = await Runner.execute(
            requests: [setter, reader],
            configuration: RunnerConfiguration(concurrency: 1),
            initialContext: ["fromA": "initial"]
        )
        XCTAssertEqual(report.items[0].contextMutations, [.set(key: "fromA", value: "1")])
        let readerRequest = try XCTUnwrap(server.requests.first(where: { $0.headers["x-from-a"] != nil }))
        XCTAssertEqual(readerRequest.headers["x-from-a"], "initial", "reader 拿到的还是初始快照，不是 setter 改后的 context")
    }

    func testPrecedenceEnvironmentInitialContextOverridesAndDataRow() async throws {
        let server = try startServer()
        let environment = APIEnvironment(name: "E", variables: [KeyValueItem(key: "token", value: "env")])
        let req = { () -> RunnerRequest in
            RunnerRequest(APIRequest(
                name: "hdr",
                url: "\(server.baseURL)/ok",
                headers: [KeyValueItem(key: "X-Token", value: "{{token}}")]
            ))
        }

        // 只有环境变量
        let envOnly = await Runner.execute(requests: [req()], environment: environment)
        XCTAssertEqual(envOnly.items[0].status, .passed)
        XCTAssertEqual(server.requests.last?.headers["x-token"], "env")

        // 初始 context 覆盖环境变量
        _ = await Runner.execute(requests: [req()], environment: environment, initialContext: ["token": "ctx"])
        XCTAssertEqual(server.requests.last?.headers["x-token"], "ctx")

        // 配置 overrides 覆盖初始 context
        let withOverrides = await Runner.execute(
            requests: [req()],
            environment: environment,
            configuration: RunnerConfiguration(overrides: ["token": "cfg"]),
            initialContext: ["token": "ctx"]
        )
        XCTAssertEqual(server.requests.last?.headers["x-token"], "cfg")

        // 数据行覆盖配置 overrides
        let source = try RunnerDataSource.parseCSV("token\nrow\n")
        let withRow = await Runner.execute(
            requests: [req()],
            environment: environment,
            configuration: RunnerConfiguration(overrides: ["token": "cfg"]),
            dataSource: source
        )
        XCTAssertEqual(withRow.items.count, 1)
        XCTAssertEqual(withRow.items[0].iterationIndex, 0)
        XCTAssertEqual(server.requests.last?.headers["x-token"], "row")
        XCTAssertEqual(withOverrides.items.count, 1)
    }

    func testExecuteScriptsFalseSkipsInvalidPreScript() async throws {
        let server = try startServer()
        let req = request(
            "skip-script",
            "\(server.baseURL)/original",
            preRequestScript: "this is not valid javascript !!!"
        )
        let withScripts = await Runner.execute(requests: [req])
        XCTAssertEqual(withScripts.items[0].status, .failed)
        XCTAssertEqual(withScripts.items[0].errorCategory, .script)

        let withoutScripts = await Runner.execute(
            requests: [req],
            configuration: RunnerConfiguration(executeScripts: false)
        )
        XCTAssertEqual(withoutScripts.items[0].status, .passed)
        XCTAssertEqual(server.requests.last?.path, "/original")
    }

    func testExecuteAssertionsFalseSkipsFailingAssertions() async throws {
        let server = try startServer()
        let req = request(
            "skip-assert",
            "\(server.baseURL)/ok",
            assertions: [AssertionRule(type: .statusEquals, status: 500)]
        )
        let withAssertions = await Runner.execute(requests: [req])
        XCTAssertEqual(withAssertions.items[0].status, .failed)
        XCTAssertEqual(withAssertions.items[0].errorCategory, .assertion)

        let withoutAssertions = await Runner.execute(
            requests: [req],
            configuration: RunnerConfiguration(executeAssertions: false)
        )
        XCTAssertEqual(withoutAssertions.items[0].status, .passed)
        XCTAssertTrue(withoutAssertions.items[0].assertions.isEmpty)
        XCTAssertEqual(withoutAssertions.items[0].statusCode, 200)
    }

    func testSSERequestIsSkippedWithoutHittingNetwork() async throws {
        let server = try startServer()
        let sse = request("stream", "\(server.baseURL)/ok", requestMode: .sse)
        let normal = request("normal", "\(server.baseURL)/ok")
        let report = await Runner.execute(requests: [sse, normal], configuration: RunnerConfiguration(concurrency: 2))
        XCTAssertEqual(report.items.map(\.status), [.skipped, .passed])
        XCTAssertEqual(report.items[0].skipReason, Runner.sseSkipReason)
        XCTAssertNil(report.items[0].statusCode)
        XCTAssertNil(report.items[0].durationMs)
        XCTAssertNil(report.items[0].errorCategory)
        XCTAssertEqual(server.requests.count, 1, "SSE 请求不发出去")
        XCTAssertEqual(report.stats.skipped, 1)
        XCTAssertEqual(report.stats.passed, 1)
        XCTAssertEqual(report.stats.successRate, 1.0, "跳过不算进成功率分母")
    }

    func testPreScriptErrorAbortsItemWithoutSending() async throws {
        let server = try startServer()
        let req = request("pre-fail", "\(server.baseURL)/ok", preRequestScript: "throw new Error('boom');")
        let report = await Runner.execute(requests: [req])
        let item = report.items[0]
        XCTAssertEqual(item.status, .failed)
        XCTAssertEqual(item.errorCategory, .script)
        XCTAssertNil(item.statusCode)
        XCTAssertNil(item.durationMs)
        XCTAssertTrue(item.errorMessage?.contains("前置脚本中止") ?? false)
        XCTAssertTrue(server.requests.isEmpty, "前置脚本出错不发请求")
    }

    func testPostScriptErrorFailsItemButKeepsResponseInfo() async throws {
        let server = try startServer()
        let req = request("post-fail", "\(server.baseURL)/ok", postResponseScript: "throw new Error('post boom');")
        let report = await Runner.execute(requests: [req])
        let item = report.items[0]
        XCTAssertEqual(item.status, .failed)
        XCTAssertEqual(item.errorCategory, .script)
        XCTAssertEqual(item.statusCode, 200)
        XCTAssertNotNil(item.durationMs)
        XCTAssertTrue(item.errorMessage?.contains("脚本错误") ?? false)
        XCTAssertEqual(server.requests.count, 1)
        XCTAssertEqual(report.stats.errorCount(for: .script), 1)
    }

    // MARK: - 失败分类

    func testTimeoutMarksFailedTimeout() async throws {
        let server = try startServer(delay: { _ in 1.0 })
        let report = await Runner.execute(
            requests: [request("slow", "\(server.baseURL)/ok")],
            configuration: RunnerConfiguration(perRequestTimeout: 0.2)
        )
        let item = report.items[0]
        XCTAssertEqual(item.status, .failed)
        XCTAssertEqual(item.errorCategory, .timeout)
        XCTAssertNil(item.statusCode)
        XCTAssertNil(item.durationMs)
        XCTAssertTrue(item.errorMessage?.contains("超时") ?? false)
        XCTAssertEqual(report.stats.timeoutCount, 1)
        XCTAssertEqual(report.stats.errorCount(for: .timeout), 1)
    }

    func testConnectionFailureMarksNetworkError() async throws {
        let req = request("refused", "http://127.0.0.1:1/refused")
        let report = await Runner.execute(requests: [req], configuration: RunnerConfiguration(perRequestTimeout: 3))
        let item = report.items[0]
        XCTAssertEqual(item.status, .failed)
        XCTAssertEqual(item.errorCategory, .network)
        XCTAssertNil(item.statusCode)
        XCTAssertNil(item.durationMs)
        XCTAssertTrue(item.errorMessage?.contains("网络错误") ?? false)
        XCTAssertEqual(report.stats.errorCount(for: .network), 1)
    }

    func testPreparationErrorMarksPreparationCategory() async throws {
        let req = request("bad-scheme", "ftp://example.com/file")
        let report = await Runner.execute(requests: [req])
        let item = report.items[0]
        XCTAssertEqual(item.status, .failed)
        XCTAssertEqual(item.errorCategory, .preparation)
        XCTAssertNil(item.statusCode)
        XCTAssertTrue(item.errorMessage?.contains("请求准备失败") ?? false)
        XCTAssertEqual(item.url, "ftp://example.com/file")
        XCTAssertEqual(report.stats.errorCount(for: .preparation), 1)
    }

    // MARK: - 请求级覆盖（timeout / redirect）

    func testRequestTimeoutOverrideTakesPrecedenceOverRunnerTimeout() async throws {
        // 服务端固定延迟 0.6s：请求级 timeoutOverride=0.2 应压过 Runner 的 perRequestTimeout=3 → 超时。
        let server = try startServer(delay: { _ in 0.6 })
        let strict = RunnerRequest(APIRequest(
            name: "strict",
            method: .get,
            url: "\(server.baseURL)/ok",
            timeoutOverride: 0.2
        ))
        let report = await Runner.execute(
            requests: [strict],
            configuration: RunnerConfiguration(perRequestTimeout: 3)
        )
        let item = report.items[0]
        XCTAssertEqual(item.status, .failed)
        XCTAssertEqual(item.errorCategory, .timeout, "请求自己的 timeoutOverride 应优先于 Runner 配置")
        XCTAssertEqual(report.stats.timeoutCount, 1)
    }

    func testRequestTimeoutOverrideCanExtendRunnerTimeout() async throws {
        // 反过来：Runner 配 0.15s，请求自己 timeoutOverride=5 → 0.6s 的响应应成功。
        let server = try startServer(delay: { _ in 0.6 })
        let generous = RunnerRequest(APIRequest(
            name: "generous",
            method: .get,
            url: "\(server.baseURL)/ok",
            timeoutOverride: 5
        ))
        let report = await Runner.execute(
            requests: [generous],
            configuration: RunnerConfiguration(perRequestTimeout: 0.15)
        )
        let item = report.items[0]
        XCTAssertEqual(item.status, .passed, "timeoutOverride 应覆盖 Runner 的短超时：\(item.errorMessage ?? "")")
        XCTAssertEqual(item.statusCode, 200)
        XCTAssertNil(report.items[0].errorCategory)
    }

    func testRequestRedirectPolicyOverrideIsHonoredInRunner() async throws {
        let server = try startServer(handler: { request in
            switch request.path {
            case "/start":
                return RunnerTestServer.Response(
                    status: 302,
                    headers: ["Location": "/final"],
                    body: Data("moved".utf8)
                )
            case "/final":
                return RunnerTestServer.Response(status: 200, body: Data("arrived".utf8))
            default:
                return RunnerTestServer.Response(status: 404, body: Data("nope".utf8))
            }
        })
        let noFollow = RunnerRequest(APIRequest(
            name: "no-follow",
            method: .get,
            url: "\(server.baseURL)/start",
            redirectPolicyOverride: RedirectPolicyOverride.none
        ))
        let follow = RunnerRequest(APIRequest(
            name: "follow",
            method: .get,
            url: "\(server.baseURL)/start"
        ))
        let report = await Runner.execute(
            requests: [noFollow, follow],
            configuration: RunnerConfiguration(concurrency: 1)
        )
        XCTAssertEqual(report.items.map(\.status), [.passed, .passed])
        XCTAssertEqual(report.items[0].statusCode, 302, "redirectPolicyOverride = none 应把 302 原样交回")
        XCTAssertEqual(report.items[1].statusCode, 200, "没设覆盖时跟随重定向")
        XCTAssertEqual(server.requests.map(\.path), ["/start", "/start", "/final"])
    }

    // MARK: - stopOnFirstFailure

    func testStopOnFirstFailureSkipsRemainingItems() async throws {
        let server = try startServer()
        let requests = [
            request("fail", "\(server.baseURL)/error"),
            request("second", "\(server.baseURL)/ok"),
            request("third", "\(server.baseURL)/ok")
        ]
        let report = await Runner.execute(
            requests: requests,
            configuration: RunnerConfiguration(concurrency: 1, stopOnFirstFailure: true)
        )
        XCTAssertEqual(report.items.map(\.status), [.failed, .skipped, .skipped])
        XCTAssertEqual(report.items[1].skipReason, Runner.stoppedByFailureSkipReason)
        XCTAssertEqual(report.items[2].skipReason, Runner.stoppedByFailureSkipReason)
        XCTAssertEqual(server.requests.count, 1, "失败之后不再发新请求")
        XCTAssertEqual(report.stats.failed, 1)
        XCTAssertEqual(report.stats.skipped, 2)
        XCTAssertEqual(report.stats.successRate, 0, "跳过的项不进成功率分母")
    }

    func testDefaultDoesNotStopOnFirstFailure() async throws {
        let server = try startServer()
        let requests = [
            request("fail", "\(server.baseURL)/error"),
            request("second", "\(server.baseURL)/ok"),
            request("third", "\(server.baseURL)/ok")
        ]
        let report = await Runner.execute(requests: requests, configuration: RunnerConfiguration(concurrency: 1))
        XCTAssertEqual(report.items.map(\.status), [.failed, .passed, .passed])
        XCTAssertEqual(server.requests.count, 3)
        XCTAssertEqual(report.stats.skipped, 0)
    }

    // MARK: - 并发 / 进度 / 取消

    func testConcurrencyLimitPeakAndWallClockSpeedup() async throws {
        let server = try startServer(delay: { _ in 0.2 })
        let requests = (0..<10).map { request("r\($0)", "\(server.baseURL)/ok") }
        let started = Date()
        let report = await Runner.execute(requests: requests, configuration: RunnerConfiguration(concurrency: 3))
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(report.items.map(\.status), Array(repeating: .passed, count: 10))
        XCTAssertLessThanOrEqual(server.peakConcurrent, 3, "在途并发峰值不能超过配置的并发数")
        XCTAssertGreaterThanOrEqual(server.peakConcurrent, 2, "确实并发了（不是串行）")
        XCTAssertLessThan(elapsed, 1.6, "串行要 2s+；并发 3 约 0.8s")
        XCTAssertEqual(report.stats.total, 10)
        XCTAssertEqual(report.stats.statusDistribution, [200: 10])
    }

    func testConcurrencyOneIsSerialAndMatchesOrdering() async throws {
        let server = try startServer(delay: { _ in 0.05 })
        let requests = (0..<4).map { request("r\($0)", "\(server.baseURL)/status/\(200 + $0)") }
        let report = await Runner.execute(requests: requests, configuration: RunnerConfiguration(concurrency: 1))
        XCTAssertEqual(report.items.map(\.statusCode), [200, 201, 202, 203])
        XCTAssertEqual(server.peakConcurrent, 1, "并发 1 时服务端同一时刻只看到一个请求")
        XCTAssertEqual(server.requests.map(\.path), ["/status/200", "/status/201", "/status/202", "/status/203"])
    }

    func testProgressCallbackCountOrderAndTotals() async throws {
        let server = try startServer(delay: { _ in 0.05 })
        let requests = (0..<5).map { request("r\($0)", "\(server.baseURL)/ok") }
        let collector = RunnerProgressCollector()
        let report = await Runner.execute(
            requests: requests,
            configuration: RunnerConfiguration(concurrency: 2),
            progress: { collector.append($0) }
        )
        let events = collector.snapshot
        XCTAssertEqual(events.count, 5, "每完成一项一次回调")
        XCTAssertEqual(events.map(\.completed), [1, 2, 3, 4, 5])
        XCTAssertEqual(events.map(\.total), [5, 5, 5, 5, 5])
        XCTAssertEqual(Set(events.map(\.item.index)), Set(0..<5))
        XCTAssertEqual(events.last?.completed, 5)
        XCTAssertEqual(Set(events.map(\.item.index)), Set(report.items.map(\.index)), "回调里的每一项都在报告里（报告本身按固定顺序排）")
        XCTAssertEqual(events.map(\.item.status), Array(repeating: .passed, count: 5))
    }

    func testCancellationStopsNewWorkAndMarksAllItemsCancelled() async throws {
        let server = try startServer(delay: { _ in 1.0 })
        let requests = (0..<6).map { request("r\($0)", "\(server.baseURL)/ok") }
        let collector = RunnerProgressCollector()
        let started = Date()
        let task = Task {
            await Runner.execute(
                requests: requests,
                configuration: RunnerConfiguration(concurrency: 2),
                progress: { collector.append($0) }
            )
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        task.cancel()
        let report = await task.value
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertTrue(report.cancelled)
        XCTAssertEqual(report.items.count, 6)
        XCTAssertEqual(report.items.map(\.status), Array(repeating: .cancelled, count: 6))
        for item in report.items {
            XCTAssertNil(item.statusCode)
            XCTAssertNil(item.durationMs)
            XCTAssertTrue(item.errorMessage?.contains("取消") ?? false)
        }
        XCTAssertLessThan(elapsed, 0.7, "取消后不应等慢响应跑完（服务端延迟 1s）")
        XCTAssertEqual(report.stats.cancelled, 6)
        XCTAssertEqual(report.stats.passed, 0)
        XCTAssertEqual(report.stats.failed, 0)
        XCTAssertEqual(report.stats.successRate, 0)
        XCTAssertEqual(collector.snapshot.count, 6, "取消的项也回调进度")
        XCTAssertEqual(collector.snapshot.map(\.completed), [1, 2, 3, 4, 5, 6])
    }

    func testAlreadyCancelledTaskProducesAllCancelledWithoutRequests() async throws {
        let server = try startServer()
        let requests = (0..<3).map { request("r\($0)", "\(server.baseURL)/ok") }
        let task = Task { () -> RunnerReport in
            withUnsafeCurrentTask { $0?.cancel() }
            return await Runner.execute(requests: requests, configuration: RunnerConfiguration(concurrency: 2))
        }
        let report = await task.value
        XCTAssertTrue(report.cancelled)
        XCTAssertEqual(report.items.map(\.status), [.cancelled, .cancelled, .cancelled])
        XCTAssertTrue(server.requests.isEmpty)
    }

    // MARK: - 数据驱动

    func testDataDrivenNByMWithDeterministicOrderingAndRowSubstitution() async throws {
        let server = try startServer()
        let byIDRequest = APIRequest(name: "by-id", url: "\(server.baseURL)/item?id={{id}}")
        let byNameRequest = APIRequest(name: "by-name", url: "\(server.baseURL)/item?name={{name}}")
        let runnerRequests = [RunnerRequest(byIDRequest), RunnerRequest(byNameRequest)]
        let source = try RunnerDataSource.parseCSV("id,name\n1,alice\n2,bob\n3,carol\n")

        let report = await Runner.execute(
            requests: runnerRequests,
            configuration: RunnerConfiguration(concurrency: 3),
            dataSource: source
        )

        XCTAssertEqual(report.items.count, 6, "3 行 × 2 请求 = 6 项")
        XCTAssertEqual(report.items.map(\.index), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(report.items.map(\.iterationIndex), [0, 0, 1, 1, 2, 2], "按数据行优先、再请求顺序排列")
        XCTAssertEqual(report.items.map(\.requestName), ["by-id", "by-name", "by-id", "by-name", "by-id", "by-name"])
        XCTAssertEqual(report.items.map(\.status), Array(repeating: .passed, count: 6))

        XCTAssertTrue(report.items[0].url.contains("id=1"))
        XCTAssertTrue(report.items[1].url.contains("name=alice"))
        XCTAssertTrue(report.items[2].url.contains("id=2"))
        XCTAssertTrue(report.items[3].url.contains("name=bob"))
        XCTAssertTrue(report.items[4].url.contains("id=3"))
        XCTAssertTrue(report.items[5].url.contains("name=carol"))

        let queries = Set(server.requests.map(\.query))
        XCTAssertEqual(queries, ["id=1", "name=alice", "id=2", "name=bob", "id=3", "name=carol"])
        XCTAssertEqual(server.requests.count, 6)
    }

    func testDataDrivenRowValuesVisibleToScriptsViaContext() async throws {
        let server = try startServer()
        let req = RunnerRequest(APIRequest(
            name: "script-row",
            url: "\(server.baseURL)/ok",
            preRequestScript: "request.setHeader('X-Row', context.get('row') + ':' + context.get('id'));",
            postResponseScript: "context.set('echo', context.get('row'));"
        ))
        let source = try RunnerDataSource.parseJSON("[{\"id\": 7, \"row\": \"a\"}, {\"id\": 8, \"row\": \"b\"}]")
        let report = await Runner.execute(requests: [req], configuration: RunnerConfiguration(concurrency: 2), dataSource: source)
        XCTAssertEqual(report.items.count, 2)
        XCTAssertEqual(report.items.map(\.iterationIndex), [0, 1])
        XCTAssertEqual(Set(server.requests.compactMap { $0.headers["x-row"] }), ["a:7", "b:8"])
        XCTAssertEqual(report.items[0].contextMutations, [.set(key: "echo", value: "a")])
        XCTAssertEqual(report.items[1].contextMutations, [.set(key: "echo", value: "b")])
    }

    // MARK: - 响应体不进结果 / 临时文件清理 / 截断

    func testLargeResponseBodyIsNotRetainedInReportAndTempFileIsRemoved() async throws {
        let server = try startServer()
        let cacheDirectory = makeScratchDirectory("cache")
        let client = HTTPClient(storageDirectory: cacheDirectory, progressInterval: 0)
        let report = await Runner.execute(
            requests: [request("big", "\(server.baseURL)/big")],
            client: client
        )

        let item = report.items[0]
        XCTAssertEqual(item.status, .passed)
        XCTAssertEqual(item.statusCode, 200)
        XCTAssertEqual(item.responseByteCount, 1024 * 1024)

        let json = try RunnerJSONExporter.exportString(report)
        XCTAssertLessThan(json.utf8.count, 4096, "报告里不能带 1MB 响应体")
        XCTAssertFalse(json.contains(String(repeating: "A", count: 64)), "报告里没有响应体内容")
        XCTAssertFalse(json.contains("\"responseBody\" :"), "结果模型里没有响应体字段")
        XCTAssertFalse(json.contains("\"body\" :"), "结果模型里没有 body 字段")

        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path)) ?? []
        XCTAssertTrue(remaining.isEmpty, "响应落盘文件用完即删，不留在缓存目录：\(remaining)")
    }

    func testAssertionAndErrorMessageAreTruncated() async throws {
        let server = try startServer()
        let longText = String(repeating: "z", count: 3000)
        let req = request(
            "long-msg",
            "\(server.baseURL)/ok",
            assertions: [AssertionRule(type: .bodyContains, text: longText)]
        )
        let configuration = RunnerConfiguration(maxAssertionMessageLength: 64, maxErrorMessageLength: 48)
        let report = await Runner.execute(requests: [req], configuration: configuration)

        let item = report.items[0]
        XCTAssertEqual(item.status, .failed)
        XCTAssertEqual(item.errorCategory, .assertion)
        let assertionMessage = try XCTUnwrap(item.assertions.first?.message)
        XCTAssertEqual(assertionMessage.count, 64)
        XCTAssertTrue(assertionMessage.hasSuffix("…"))
        XCTAssertLessThanOrEqual(item.assertions.first?.expected?.count ?? 0, 64)
        let errorMessage = try XCTUnwrap(item.errorMessage)
        XCTAssertEqual(errorMessage.count, 48)
        XCTAssertTrue(errorMessage.hasSuffix("…"))

        // 默认上限 500：长断言消息也被截到 500。
        let defaultReport = await Runner.execute(requests: [req])
        let defaultMessage = try XCTUnwrap(defaultReport.items[0].assertions.first?.message)
        XCTAssertEqual(defaultMessage.count, 500)
        XCTAssertTrue(defaultMessage.hasSuffix("…"))
    }

    func testTruncateHelperEdgeCases() {
        XCTAssertEqual(RunnerText.truncate("abc", limit: 10), "abc")
        XCTAssertEqual(RunnerText.truncate("abcdef", limit: 6), "abcdef")
        XCTAssertEqual(RunnerText.truncate("abcdef", limit: 5), "abcd…")
        XCTAssertEqual(RunnerText.truncate("abcdef", limit: 1), "…")
        XCTAssertEqual(RunnerText.truncate("abcdef", limit: 0), "")
    }

    // MARK: - 凭据 / 环境 / 项目目录透传

    func testCredentialPlaceholderResolvedPerItemThroughCredentialCache() async throws {
        let server = try startServer()
        let table = CredentialTable([
            StoredCredential(id: "c1", name: "Bearer", kind: .bearer, secret: .bearer(token: "tok-123"))
        ])
        let req = RunnerRequest(APIRequest(
            name: "cred",
            url: "\(server.baseURL)/ok",
            headers: [KeyValueItem(key: "X-Cred", value: "{{cred:c1}}")]
        ))
        let report = await Runner.execute(requests: [req], credentials: table)
        XCTAssertEqual(report.items[0].status, .passed)
        XCTAssertEqual(server.requests[0].headers["x-cred"], "tok-123")
    }

    func testResponseBodyNotReadWhenNoScriptsOrAssertions() async throws {
        let server = try startServer()
        let cacheDirectory = makeScratchDirectory("cache-noread")
        let client = HTTPClient(storageDirectory: cacheDirectory)
        let report = await Runner.execute(requests: [request("ok", "\(server.baseURL)/ok")], client: client)
        XCTAssertEqual(report.items[0].responseByteCount, 11)
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path)) ?? []
        XCTAssertTrue(remaining.isEmpty)
    }

    // MARK: - 集合 / 分组继承（inheritances）

    func testRunnerAppliesPerRequestInheritanceHeadersAuthAndVariables() async throws {
        let server = try startServer()
        let table = CredentialTable([
            StoredCredential(id: "c-coll", name: "Coll Bearer", kind: .bearer, secret: .bearer(token: "tok-coll"))
        ])
        let req = RunnerRequest(APIRequest(
            name: "继承",
            url: "\(server.baseURL)/{{pathSeg}}",
            headers: [KeyValueItem(key: "X-Request", value: "req")]
        ))
        let group = CollectionGroup(
            name: "内层",
            items: [.request(req.request)],
            variables: [KeyValueItem(key: "pathSeg", value: "from-group")]
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.group(group)],
            variables: [KeyValueItem(key: "pathSeg", value: "from-collection")],
            headers: [
                KeyValueItem(key: "X-Col", value: "col"),
                KeyValueItem(key: "X-Request", value: "col")
            ],
            auth: .credentialRef("c-coll")
        )
        let inheritance = try XCTUnwrap(collection.inheritance(forRequestID: req.id))
        let report = await Runner.execute(
            requests: [req],
            inheritances: [req.id: inheritance],
            credentials: table
        )
        XCTAssertEqual(report.items[0].status, .passed, report.items[0].errorMessage ?? "nil")
        XCTAssertEqual(report.items[0].url.hasSuffix("/from-collection"), true, "集合级变量高于分组级")
        let received = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(received.headers["x-col"], "col")
        XCTAssertEqual(received.headers["x-request"], "req", "请求自身头覆盖集合同名头")
        XCTAssertEqual(received.headers["authorization"], "Bearer tok-coll", "集合 auth 由 Runner 逐项注入")
    }

    func testRunnerWithoutInheritanceForRequestKeepsLegacyBehavior() async throws {
        let server = try startServer()
        let withInheritance = RunnerRequest(APIRequest(name: "继承", url: "\(server.baseURL)/ok"))
        let withoutInheritance = RunnerRequest(APIRequest(name: "不继承", url: "\(server.baseURL)/ok"))
        let group = CollectionGroup(
            name: "内层",
            items: [.request(withInheritance.request), .request(withoutInheritance.request)],
            headers: [KeyValueItem(key: "X-Group", value: "yes")]
        )
        let collection = CollectionGroup(name: "集合", items: [.group(group)])
        let inheritance = try XCTUnwrap(collection.inheritance(forRequestID: withInheritance.id))
        let report = await Runner.execute(
            requests: [withInheritance, withoutInheritance],
            configuration: RunnerConfiguration(concurrency: 1),
            inheritances: [withInheritance.id: inheritance]
        )
        XCTAssertEqual(report.items.map(\.status), [.passed, .passed])
        let inherited = server.requests.first { $0.path == "/ok" }
        XCTAssertEqual(inherited?.headers["x-group"], "yes")
        let allGroupHeaders = server.requests.map { $0.headers["x-group"] ?? "" }
        XCTAssertEqual(allGroupHeaders.filter { $0 == "yes" }.count, 1, "只给字典里有的请求套继承")
        XCTAssertEqual(allGroupHeaders.filter { $0.isEmpty }.count, 1, "没传继承的请求保持旧行为")
    }
}
