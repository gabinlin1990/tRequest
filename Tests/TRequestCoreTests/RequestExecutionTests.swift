import XCTest
@testable import TRequestCore

/// `RequestExecution` 编排：前置脚本 → 变量准备 → 发送 → 后置脚本 + 声明式断言 → context。
final class RequestExecutionTests: XCTestCase {

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
    }

    private func makeClient() -> HTTPClient {
        HTTPClient(configuration: MockURLProtocol.makeConfiguration())
    }

    private func jsonStub(status: Int = 200, body: String = "{\"ok\":true}", headers: [String: String] = ["Content-Type": "application/json"]) {
        MockURLProtocol.reset(stub: .init(statusCode: status, headers: headers, body: Data(body.utf8)))
    }

    // MARK: - 没有脚本 / 断言：与旧行为一致

    func testNoScriptsOrAssertionsSendsUnchangedAndReadsNoResponseBody() async throws {
        MockURLProtocol.reset(stub: .init(
            statusCode: 201,
            headers: ["Content-Type": "application/json", "X-Server": "yes"],
            body: Data("{\"created\":true}".utf8)
        ))
        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "host", value: "https://api.test"),
            KeyValueItem(key: "disabled", value: "x", enabled: false)
        ])
        let request = APIRequest(
            name: "创建",
            method: .post,
            url: "{{host}}/users",
            queryItems: [KeyValueItem(key: "q", value: "1")],
            headers: [KeyValueItem(key: "X-Trace", value: "t-1")],
            body: .rawJSON("{\"name\":\"alice\"}")
        )

        let result = try await RequestExecution.run(request, environment: environment, client: makeClient(), timeout: 10)

        XCTAssertFalse(result.aborted)
        XCTAssertNil(result.scriptError)
        XCTAssertNil(result.assertionSummary)
        XCTAssertTrue(result.scriptLogs.isEmpty)
        XCTAssertTrue(result.assertions.isEmpty)
        XCTAssertFalse(result.hasFailedAssertions)
        XCTAssertTrue(result.context.isEmpty)
        XCTAssertTrue(result.contextMutations.isEmpty)
        XCTAssertTrue(result.environmentMutations.isEmpty)
        XCTAssertEqual(result.preRequestDurationMs, 0)
        XCTAssertEqual(result.postResponseDurationMs, 0)
        XCTAssertEqual(result.request, request, "没有前置脚本：请求原样不动")
        XCTAssertEqual(result.response?.statusCode, 201)
        // 没有脚本也没有启用的断言：连响应体前缀都不多读一个字节。
        XCTAssertEqual(result.response?.body.totalBytesRead, 0)

        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.url?.absoluteString, "https://api.test/users?q=1")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Trace"), "t-1")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(MockURLProtocol.bodies.first ?? nil)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "{\"name\":\"alice\"}")
    }

    // MARK: - 前置脚本

    func testPreRequestScriptModifiesRequestAndEnvBeforeSend() async throws {
        jsonStub()
        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "base", value: "https://api.test"),
            KeyValueItem(key: "version", value: "v1")
        ])
        let request = APIRequest(
            method: .get,
            url: "{{base}}/users",
            preRequestScript: """
            request.method = "post";
            request.url = request.url + "/" + env.get("version");
            env.set("computed", "from-pre");
            request.setHeader("X-Computed", "{{computed}}");
            request.setHeader("X-Base", env.get("base"));
            request.setQuery("page", "2");
            request.body = JSON.stringify({ name: "alice" });
            console.log("pre done");
            """
        )

        let result = try await RequestExecution.run(request, environment: environment, client: makeClient(), timeout: 10)

        XCTAssertFalse(result.aborted)
        XCTAssertNil(result.scriptError)
        XCTAssertEqual(result.scriptLogs, ["pre done"])
        XCTAssertEqual(result.environmentMutations, [.set(key: "computed", value: "from-pre")])
        XCTAssertEqual(result.environment["computed"], "from-pre")
        XCTAssertEqual(result.request.method, .post)
        XCTAssertEqual(result.request.url, "{{base}}/users/v1", "前置改过的请求快照保留占位符原文")

        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(sent.httpMethod, "POST")
        let components = try XCTUnwrap(URLComponents(url: try XCTUnwrap(sent.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "/users/v1")
        XCTAssertEqual(components.queryItems?.first(where: { $0.name == "page" })?.value, "2")
        // env.set 只影响本次执行：占位符解析能看到它
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Computed"), "from-pre")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Base"), "https://api.test")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "text/plain", "raw 正文由脚本写入后按原请求体类型规则回写")
        let body = try XCTUnwrap(MockURLProtocol.bodies.first ?? nil)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "{\"name\":\"alice\"}")
    }

    func testContextOverridesEnvironmentForPlaceholders() async throws {
        jsonStub()
        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "host", value: "https://env.test"),
            KeyValueItem(key: "token", value: "env-token"),
            KeyValueItem(key: "onlyEnv", value: "env-value")
        ])
        let request = APIRequest(
            url: "{{host}}/me",
            queryItems: [KeyValueItem(key: "fromEnv", value: "{{onlyEnv}}")],
            headers: [KeyValueItem(key: "Authorization", value: "Bearer {{token}}")]
        )

        let result = try await RequestExecution.run(
            request,
            environment: environment,
            context: ["host": "https://ctx.test", "token": "ctx-token"],
            client: makeClient(),
            timeout: 10
        )

        XCTAssertNil(result.scriptError)
        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        let url = try XCTUnwrap(sent.url?.absoluteString)
        XCTAssertTrue(url.hasPrefix("https://ctx.test/me?"), "context 覆盖同名环境变量：\(url)")
        XCTAssertTrue(url.contains("fromEnv=env-value"), "环境里独有的变量照常可用：\(url)")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer ctx-token")
    }

    func testPreScriptContextMutationAffectsPlaceholdersInSameRequest() async throws {
        jsonStub()
        let environment = APIEnvironment(name: "E", variables: [
            KeyValueItem(key: "host", value: "https://env.test")
        ])
        let request = APIRequest(
            url: "{{host}}/{{path}}",
            preRequestScript: """
            context.set("path", "v2/users");
            context.set("host", "https://ctx.test");
            """
        )

        let result = try await RequestExecution.run(request, environment: environment, client: makeClient(), timeout: 10)

        XCTAssertNil(result.scriptError)
        let sent = try XCTUnwrap(MockURLProtocol.requests.first)
        XCTAssertEqual(sent.url?.absoluteString, "https://ctx.test/v2/users")
        XCTAssertEqual(result.contextMutations, [
            .set(key: "path", value: "v2/users"),
            .set(key: "host", value: "https://ctx.test")
        ])
        XCTAssertEqual(result.context, ["path": "v2/users", "host": "https://ctx.test"])
    }

    func testPreRequestScriptErrorAbortsSendAndKeepsViewsBeforeError() async throws {
        MockURLProtocol.reset()
        let request = APIRequest(
            url: "https://api.test/x",
            headers: [KeyValueItem(key: "X-A", value: "1")],
            preRequestScript: """
            context.set("beforeError", "kept");
            console.log("before");
            throw new Error("boom");
            """
        )

        let result = try await RequestExecution.run(request, client: makeClient(), timeout: 10)

        XCTAssertTrue(result.aborted)
        XCTAssertNil(result.response)
        XCTAssertNil(result.preparation)
        let error = try XCTUnwrap(result.preRequestError)
        XCTAssertEqual(error.kind, .runtime)
        XCTAssertTrue(error.message.contains("boom"), error.message)
        XCTAssertEqual(result.postResponseError, nil)
        XCTAssertEqual(result.scriptError?.kind, .runtime)
        XCTAssertEqual(result.scriptLogs, ["before"])
        XCTAssertEqual(result.context["beforeError"], "kept")
        XCTAssertEqual(result.contextMutations, [.set(key: "beforeError", value: "kept")])
        XCTAssertTrue(result.assertions.isEmpty)
        XCTAssertTrue(MockURLProtocol.requests.isEmpty, "前置脚本出错应中止发送，一个请求都不发")
        XCTAssertNil(result.assertionSummary)
    }

    func testPreRequestScriptSyntaxErrorAbortsSend() async throws {
        MockURLProtocol.reset()
        let request = APIRequest(url: "https://api.test/x", preRequestScript: "if (")

        let result = try await RequestExecution.run(request, client: makeClient(), timeout: 10)

        XCTAssertTrue(result.aborted)
        XCTAssertEqual(result.preRequestError?.kind, .syntax)
        XCTAssertNil(result.response)
        XCTAssertTrue(MockURLProtocol.requests.isEmpty)
    }

    func testPreRequestScriptTimeoutAbortsSend() async throws {
        try XCTSkipUnless(ScriptEngine.supportsExecutionTimeout, "当前系统没有超时符号，跳过死循环测试")
        MockURLProtocol.reset()
        let request = APIRequest(url: "https://api.test/x", preRequestScript: "while (true) {}")

        let result = try await RequestExecution.run(
            request,
            limits: ScriptLimits(timeoutMs: 150),
            client: makeClient(),
            timeout: 10
        )

        XCTAssertTrue(result.aborted)
        XCTAssertEqual(result.preRequestError?.kind, .timeout)
        XCTAssertTrue(result.preRequestError?.message.contains("脚本执行超时") ?? false)
        XCTAssertNil(result.response)
        XCTAssertTrue(MockURLProtocol.requests.isEmpty)
    }

    func testPrepareThrowsOnInvalidURLRewrittenByPreScript() {
        let request = APIRequest(url: "https://api.test/x", preRequestScript: "request.url = 'http://[::1/nope';")
        XCTAssertThrowsError(try RequestExecution.prepare(request)) { error in
            guard case HTTPClientError.invalidURL = error else {
                return XCTFail("应为 invalidURL，实际 \(error)")
            }
        }
        XCTAssertTrue(MockURLProtocol.requests.isEmpty)
    }

    func testWhitespaceOnlyScriptsAndDisabledAssertionsReadNoBody() async throws {
        jsonStub()
        let request = APIRequest(
            url: "https://api.test/x",
            preRequestScript: "  \n  ",
            postResponseScript: "\n\t\n",
            assertions: [AssertionRule(type: .statusIsOk, enabled: false)]
        )
        let result = try await RequestExecution.run(request, client: makeClient(), timeout: 10)
        XCTAssertNil(result.scriptError)
        XCTAssertNil(result.preRequestError)
        XCTAssertNil(result.postResponseError)
        XCTAssertTrue(result.assertions.isEmpty)
        XCTAssertEqual(result.response?.body.totalBytesRead, 0, "停用的断言也不该读响应体")
        XCTAssertEqual(result.request, request)
    }

    // MARK: - 后置脚本 + 声明式断言

    func testPostResponseScriptReadsResponseSetsContextAndAsserts() async throws {
        jsonStub(body: "{\"token\":\"abc\",\"items\":[1,2]}", headers: ["Content-Type": "application/json", "X-Trace": "t1"])
        let request = APIRequest(
            url: "https://api.test/login",
            postResponseScript: """
            var data = JSON.parse(response.body);
            console.log("status", response.status);
            context.set("token", data.token);
            assert.status(200);
            assert.isOk();
            assert.jsonPath("$.token", "abc");
            assert.jsonPath("$.items[*]");
            assert.responseTime(5000);
            assert.header("X-Trace", "t1");
            assert.bodyContains("abc");
            """
        )

        let result = try await RequestExecution.run(request, client: makeClient(), timeout: 10)

        XCTAssertNil(result.scriptError)
        XCTAssertEqual(result.context["token"], "abc")
        XCTAssertEqual(result.contextMutations, [.set(key: "token", value: "abc")])
        XCTAssertEqual(result.scriptLogs, ["status 200"])
        XCTAssertEqual(result.assertions.count, 7)
        XCTAssertTrue(result.assertions.allSatisfy(\.passed))
        XCTAssertEqual(result.assertions.map(\.kind), [
            .statusEquals, .statusIsOk, .jsonPathEquals, .jsonPathExists, .responseTime, .headerEquals, .bodyContains
        ])
        XCTAssertEqual(result.assertionSummary, "断言 7/7 通过")
        XCTAssertFalse(result.hasFailedAssertions)
        XCTAssertGreaterThan(result.postResponseDurationMs, 0)
    }

    func testDeclarativeAssertionsRunBeforePostScriptAssertionsInOrder() async throws {
        jsonStub(body: "{\"ok\":true,\"code\":1}")
        let request = APIRequest(
            url: "https://api.test/x",
            postResponseScript: """
            assert.status(201);
            assert.jsonPath("$.ok");
            """,
            assertions: [
                AssertionRule(type: .statusEquals, name: "状态 200", status: 200),
                AssertionRule(type: .jsonPathEquals, name: "code 0", path: "$.code", expected: "0"),
                AssertionRule(type: .bodyContains, name: "包含 ok", text: "ok"),
                AssertionRule(type: .headerExists, name: "无此响应头", header: "X-Missing"),
                AssertionRule(type: .statusIsOk, name: "停用的", enabled: false),
                AssertionRule(type: .statusEquals, name: "缺参数", status: nil)
            ]
        )

        let result = try await RequestExecution.run(request, client: makeClient(), timeout: 10)

        XCTAssertNil(result.scriptError)
        XCTAssertEqual(result.assertions.map(\.name), [
            "状态 200", "code 0", "包含 ok", "无此响应头", "缺参数", "status", "jsonPath($.ok)"
        ])
        XCTAssertEqual(result.assertions.map(\.passed), [true, false, true, false, false, false, true])
        XCTAssertEqual(result.passedCount, 3)
        XCTAssertEqual(result.failedCount, 4)
        XCTAssertTrue(result.hasFailedAssertions)
        XCTAssertEqual(result.assertionSummary, "断言 3/7 通过")
        // JSONPath 等值失败带实际 / 期望值
        let codeFailure = result.assertions[1]
        XCTAssertEqual(codeFailure.actual, "1")
        XCTAssertEqual(codeFailure.expected, "0")
        XCTAssertEqual(codeFailure.path, "$.code")
    }

    func testPostResponseScriptErrorKeepsResponseAssertionsAndContext() async throws {
        jsonStub()
        let request = APIRequest(
            url: "https://api.test/x",
            postResponseScript: """
            context.set("a", "1");
            assert.status(200);
            throw new Error("post-boom");
            """
        )

        let result = try await RequestExecution.run(request, client: makeClient(), timeout: 10)

        XCTAssertFalse(result.aborted)
        XCTAssertNotNil(result.response)
        XCTAssertNil(result.preRequestError)
        let error = try XCTUnwrap(result.postResponseError)
        XCTAssertEqual(error.kind, .runtime)
        XCTAssertTrue(error.message.contains("post-boom"), error.message)
        XCTAssertEqual(result.scriptError?.message, error.message)
        XCTAssertEqual(result.assertions.count, 1)
        XCTAssertTrue(result.assertions[0].passed)
        XCTAssertEqual(result.context["a"], "1")
        XCTAssertEqual(result.contextMutations, [.set(key: "a", value: "1")])
    }

    func testResponseBodyPrefixIsReadOnceSharedAndLimited() async throws {
        let payload = String(repeating: "a", count: 300) + String(repeating: "b", count: 399_700)
        let payloadBytes = Data(payload.utf8)
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: payloadBytes))

        let limits = ScriptLimits(timeoutMs: 2000, responseBodyByteLimit: 256)
        let request = APIRequest(
            url: "https://api.test/big",
            postResponseScript: """
            console.log(response.bodyByteCount);
            console.log(response.bodyTruncated);
            console.log(response.body.length);
            console.log(response.body.indexOf("b") >= 0);
            """,
            assertions: [
                AssertionRule(type: .bodyContains, name: "含 b", text: "b"),
                AssertionRule(type: .statusIsOk, name: "2xx")
            ]
        )

        let result = try await RequestExecution.run(request, limits: limits, client: makeClient(), timeout: 10)

        XCTAssertNil(result.scriptError)
        XCTAssertEqual(result.scriptLogs, ["\(payloadBytes.count)", "true", "256", "false"])
        XCTAssertEqual(result.assertions.map(\.passed), [false, true])
        XCTAssertTrue(result.assertions[0].message.contains("前一段内容"), result.assertions[0].message)
        // 后置脚本和声明式断言共用同一份快照：只读一次 256 字节前缀，不整块读 400 KB。
        let body = try XCTUnwrap(result.response?.body)
        XCTAssertEqual(body.totalBytesRead, 256, "实际读了 \(body.totalBytesRead) 字节")
        XCTAssertEqual(body.byteCount, payloadBytes.count)
    }

    // MARK: - context 链式传递

    func testContextChainPassesVariablesFromOneRequestToTheNext() async throws {
        // 请求 A：后置脚本把 token / next 写进 context。
        jsonStub(body: "{\"token\":\"t-123\",\"next\":\"/profile\"}")
        let requestA = APIRequest(
            method: .post,
            url: "https://api.test/login",
            postResponseScript: """
            var d = JSON.parse(response.body);
            context.set("token", d.token);
            context.set("next", d.next);
            """
        )
        let first = try await RequestExecution.run(requestA, context: [:], client: makeClient(), timeout: 10)
        XCTAssertEqual(first.context, ["token": "t-123", "next": "/profile"])

        // 请求 B：拿 A 的 context（调用方把它存成运行时上下文）——占位符 + 前置脚本都能用。
        jsonStub()
        let requestB = APIRequest(
            url: "https://api.test{{next}}",
            headers: [KeyValueItem(key: "Authorization", value: "Bearer {{token}}")],
            preRequestScript: """
            request.setHeader("X-Seen", context.get("token"));
            context.set("step", "two");
            """
        )
        let second = try await RequestExecution.run(requestB, context: first.context, client: makeClient(), timeout: 10)

        let sent = try XCTUnwrap(MockURLProtocol.requests.last)
        XCTAssertEqual(sent.url?.absoluteString, "https://api.test/profile")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer t-123")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "X-Seen"), "t-123")
        XCTAssertEqual(second.context["token"], "t-123", "已有 context 保留")
        XCTAssertEqual(second.context["step"], "two", "新变量合并进去")
        XCTAssertEqual(second.contextMutations, [.set(key: "step", value: "two")])
    }

    func testContextUnsetMutationAppliedAndRecorded() async throws {
        jsonStub()
        let request = APIRequest(
            url: "https://api.test/x",
            postResponseScript: """
            context.unset("token");
            context.set("k", "v");
            """
        )
        let result = try await RequestExecution.run(
            request,
            context: ["token": "x", "old": "y"],
            client: makeClient(),
            timeout: 10
        )
        XCTAssertEqual(result.context, ["old": "y", "k": "v"])
        XCTAssertEqual(result.contextMutations, [.unset(key: "token"), .set(key: "k", value: "v")])
    }

    func testScriptCredentialProviderBridgeIsPassedThrough() async throws {
        jsonStub()
        let request = APIRequest(
            url: "https://api.test/x",
            preRequestScript: """
            console.log(credential("token-1"));
            console.log(credential("missing"));
            """
        )
        let result = try await RequestExecution.run(
            request,
            scriptCredentialProvider: { id in id == "token-1" ? "secret-abc" : nil },
            client: makeClient(),
            timeout: 10
        )
        XCTAssertNil(result.scriptError)
        XCTAssertEqual(result.scriptLogs, ["secret-abc", "null"])
    }

    // MARK: - 错误 / 取消

    func testNetworkFailurePropagatesAfterPreScriptRan() async throws {
        MockURLProtocol.reset(stub: .init(error: URLError(.notConnectedToInternet)))
        let request = APIRequest(url: "https://api.test/x", preRequestScript: "context.set(\"ran\", \"yes\");")

        // prepare 阶段已经跑过前置脚本、产出了新的 context（调用方可以先把它落下来）。
        let preparation = try RequestExecution.prepare(request)
        XCTAssertEqual(preparation.context["ran"], "yes")
        XCTAssertFalse(preparation.isAborted)

        do {
            _ = try await RequestExecution.run(request, client: makeClient(), timeout: 10)
            XCTFail("网络错误应抛出")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        } catch {
            XCTFail("应为 URLError，实际 \(error)")
        }
    }

    func testCancellationPropagates() async throws {
        MockURLProtocol.reset(stub: .init(statusCode: 200, headers: [:], body: Data("late".utf8), delay: 3.0))
        let task = Task {
            try await RequestExecution.run(APIRequest(url: "https://api.test/slow"), client: makeClient(), timeout: 30)
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        let startedCancelling = DispatchTime.now().uptimeNanoseconds
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消后不应正常返回结果")
        } catch {
            // CancellationError / URLError.cancelled 都接受
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startedCancelling) / 1_000_000
        XCTAssertLessThan(elapsedMs, 2_000, "取消应立即生效（实际 \(elapsedMs) ms）")
    }

    // MARK: - 真实 socket 集成（前置改请求 → 服务器收到 → 后置提取 context → 下一个请求带上）

    func testRealSocketServerSeesScriptModifiedRequestsAndChainedContext() async throws {
        let server = try LocalHTTPTestServer { request in
            if request.path == "/login" {
                return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"token\":\"xyz\"}".utf8))
            }
            return .init(status: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":true}".utf8))
        }
        server.start()
        defer { server.stop() }
        let client = HTTPClient()

        let requestA = APIRequest(
            method: .post,
            url: server.baseURL + "/login",
            headers: [KeyValueItem(key: "X-Pre", value: "1")],
            body: .rawJSON("{\"user\":\"alice\"}"),
            preRequestScript: "request.setHeader('X-From-Script', env.get('tag'));",
            postResponseScript: "context.set('token', JSON.parse(response.body).token); assert.status(200);"
        )
        let first = try await RequestExecution.run(
            requestA,
            environment: APIEnvironment(name: "E", variables: [KeyValueItem(key: "tag", value: "v1")]),
            client: client,
            timeout: 10
        )
        XCTAssertNil(first.scriptError)
        XCTAssertEqual(first.context["token"], "xyz")
        XCTAssertEqual(first.assertions.map(\.passed), [true])

        let loginRequest = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(loginRequest.path, "/login")
        XCTAssertEqual(loginRequest.headers["x-from-script"], "v1")
        XCTAssertEqual(loginRequest.headers["x-pre"], "1")
        XCTAssertEqual(String(decoding: loginRequest.body, as: UTF8.self), "{\"user\":\"alice\"}")

        let requestB = APIRequest(
            url: server.baseURL + "/me",
            headers: [
                KeyValueItem(key: "Authorization", value: "Bearer {{token}}"),
                KeyValueItem(key: "X-Tag", value: "{{tag}}")
            ],
            assertions: [AssertionRule(type: .statusIsOk, name: "200 系")]
        )
        let second = try await RequestExecution.run(
            requestB,
            environment: APIEnvironment(name: "E", variables: [KeyValueItem(key: "tag", value: "v1")]),
            context: first.context,
            client: client,
            timeout: 10
        )
        XCTAssertEqual(second.assertions.map(\.passed), [true])
        let meRequest = try XCTUnwrap(server.requests.last)
        XCTAssertEqual(meRequest.path, "/me")
        XCTAssertEqual(meRequest.headers["authorization"], "Bearer xyz")
        XCTAssertEqual(meRequest.headers["x-tag"], "v1")
    }
}
