import XCTest
@testable import TRequestCore

/// WebSocket 消息求值（`WebSocketMessageEvaluator`）：每条入站文本消息跑一次声明式断言 + 后置脚本，
/// 消息 = `pm.response`（status 101 / body = 消息文本），二进制消息跳过，没配置不求值，前缀截断 / 脚本错误 /
/// 变量跨消息累积。
final class WebSocketMessageEvaluationTests: XCTestCase {

    private func socketRequest(
        postScript: String = "",
        assertions: [AssertionRule] = [],
        url: String = "ws://127.0.0.1:8080/echo"
    ) -> APIRequest {
        APIRequest(url: url, postResponseScript: postScript, assertions: assertions, requestMode: .websocket)
    }

    // MARK: - hasConfiguration

    func testHasConfigurationRequiresPostScriptOrEnabledAssertionRule() {
        XCTAssertFalse(WebSocketMessageEvaluator.hasConfiguration(for: socketRequest()))
        XCTAssertFalse(WebSocketMessageEvaluator.hasConfiguration(for: socketRequest(postScript: "   \n ")))
        let disabled = AssertionRule(type: .jsonPathExists, enabled: false, path: "$.ok")
        XCTAssertFalse(WebSocketMessageEvaluator.hasConfiguration(for: socketRequest(assertions: [disabled])))
        let enabled = AssertionRule(type: .jsonPathExists, enabled: true, path: "$.ok")
        XCTAssertTrue(WebSocketMessageEvaluator.hasConfiguration(for: socketRequest(assertions: [enabled])))
        XCTAssertTrue(WebSocketMessageEvaluator.hasConfiguration(for: socketRequest(postScript: "assert.ok(true);")))
    }

    // MARK: - 声明式断言（JSONPath / body / 状态码 / 响应头 / 耗时）

    func testDeclarativeJSONPathAssertionsEvaluateAgainstMessageText() {
        let request = socketRequest(assertions: [
            AssertionRule(type: .jsonPathEquals, name: "类型是 greeting", path: "$.type", expected: "greeting"),
            AssertionRule(type: .jsonPathExists, path: "$.missing"),
            AssertionRule(type: .bodyContains, text: "hello")
        ])
        let result = WebSocketMessageEvaluator.evaluate(
            request: request,
            payload: .text("{\"type\":\"greeting\",\"text\":\"hello world\"}")
        )
        let outcomes = result?.assertions ?? []
        XCTAssertEqual(outcomes.map(\.passed), [true, false, true])
        XCTAssertEqual(outcomes[0].name, "类型是 greeting")
        XCTAssertEqual(outcomes[0].kind, .jsonPathEquals)
        XCTAssertEqual(outcomes[1].kind, .jsonPathExists)
        XCTAssertTrue(result?.hasFailedAssertions == true)
        XCTAssertEqual(result?.passedCount, 2)
        XCTAssertEqual(result?.failedCount, 1)
        XCTAssertEqual(result?.assertionSummary, "断言 2/3 通过")
    }

    func testStatusAndHeaderAssertionsTargetHandshake() {
        let request = socketRequest(assertions: [
            AssertionRule(type: .statusEquals, status: 101),
            AssertionRule(type: .statusIsOk),
            AssertionRule(type: .headerEquals, expected: "abc", header: "Sec-WebSocket-Accept"),
            AssertionRule(type: .headerExists, header: "X-Missing")
        ])
        let result = WebSocketMessageEvaluator.evaluate(
            request: request,
            handshakeStatusCode: 101,
            handshakeHeaders: ["sec-websocket-accept": "abc"],
            payload: .text("hi")
        )
        let outcomes = result?.assertions ?? []
        XCTAssertEqual(outcomes.map(\.passed), [true, false, true, false], "状态码断言针对握手码 101（不是 2xx 所以 statusIsOk 失败）；响应头取握手头")
        XCTAssertEqual(outcomes[0].actual, "101")
    }

    func testElapsedMsFeedsResponseTimeAssertionsAndScript() {
        let request = socketRequest(
            postScript: "console.log(String(pm.response.responseTime));",
            assertions: [AssertionRule(type: .responseTime, maxMs: 500)]
        )
        let result = WebSocketMessageEvaluator.evaluate(
            request: request,
            payload: .text("tick"),
            elapsedMs: 250
        )
        XCTAssertEqual(result?.assertions.map(\.passed), [true])
        XCTAssertEqual(result?.logs, ["250"])
    }

    // MARK: - 后置脚本（pm.response = 这条消息）

    func testPostScriptSeesMessageAsResponseWithHandshakeStatus() {
        let script = """
        console.log(pm.response.code);
        console.log(pm.response.text());
        console.log(String(pm.request.url));
        pm.test('body has hello', function () {
          pm.expect(pm.response.text()).to.include('hello');
        });
        pm.test('status is 101', function () {
          pm.response.to.have.status(101);
        });
        pm.test('json field', function () {
          pm.expect(pm.response.json().n).to.eql(2);
        });
        """
        let request = socketRequest(postScript: script)
        let result = WebSocketMessageEvaluator.evaluate(
            request: request,
            payload: .text("{\"hello\":true,\"n\":2}")
        )
        XCTAssertNil(result?.error)
        XCTAssertEqual(result?.logs, ["101", "{\"hello\":true,\"n\":2}", "ws://127.0.0.1:8080/echo"])
        XCTAssertEqual(result?.assertions.map(\.name), ["body has hello", "status is 101", "json field"])
        XCTAssertEqual(result?.assertions.map(\.passed), [true, true, true])
        XCTAssertEqual(result?.passedCount, 3)
        XCTAssertEqual(result?.failedCount, 0)
        XCTAssertFalse(result?.hasFailedAssertions ?? true)
        XCTAssertGreaterThanOrEqual(result?.durationMs ?? -1, 0)
    }

    func testFailingPmTestAndAssertionsAreRecordedWithoutThrowing() {
        let script = """
        pm.test('expect fails', function () {
          pm.expect(pm.response.text()).to.eql('nope');
        });
        assert.jsonPath('$.missing', 'x');
        assert.status(200);
        pm.test('still runs after failures', function () {
          pm.expect(true).to.be.true;
        });
        """
        let request = socketRequest(postScript: script)
        let result = WebSocketMessageEvaluator.evaluate(request: request, payload: .text("{\"a\":1}"))
        XCTAssertNil(result?.error, "pm.test 里的失败只是断言失败，不是脚本错误")
        let outcomes = result?.assertions ?? []
        XCTAssertEqual(outcomes.map(\.passed), [false, false, false, true])
        XCTAssertEqual(outcomes[0].name, "expect fails")
        XCTAssertEqual(result?.failedCount, 3)
        XCTAssertEqual(result?.passedCount, 1)
        XCTAssertTrue(result?.hasFailedAssertions == true)
    }

    func testDeclarativeAssertionsRunBeforePostScriptAssertions() {
        let request = socketRequest(
            postScript: "assert.bodyContains('hi');",
            assertions: [AssertionRule(type: .jsonPathExists, path: "$.a")]
        )
        let result = WebSocketMessageEvaluator.evaluate(request: request, payload: .text("{\"a\":1,\"text\":\"hi\"}"))
        XCTAssertEqual(result?.assertions.map(\.kind), [.jsonPathExists, .bodyContains])
        XCTAssertEqual(result?.assertions.map(\.passed), [true, true])
    }

    func testScriptExceptionIsRecordedAndKeepsEarlierAssertions() {
        let script = """
        pm.test('before boom', function () { pm.expect(1).to.eql(1); });
        throw new Error('boom');
        """
        let request = socketRequest(postScript: script)
        let result = WebSocketMessageEvaluator.evaluate(request: request, payload: .text("x"))
        XCTAssertNotNil(result?.error)
        XCTAssertEqual(result?.error?.kind, .runtime)
        XCTAssertEqual(result?.assertions.map(\.passed), [true], "出错前的断言保留")
        XCTAssertEqual(result?.assertions.count, 1)
    }

    // MARK: - 变量跨消息累积 / 请求快照

    func testEnvironmentAndContextMutationsCarryToNextMessage() {
        let request = socketRequest(postScript: """
        var prev = pm.environment.get('last') || 'none';
        pm.environment.set('last', prev + '|' + pm.response.text());
        pm.globals.set('count', String(Number(pm.globals.get('count') || 0) + 1));
        pm.test('sees previous', function () { pm.expect(prev).to.eql('none'); });
        """)
        let first = WebSocketMessageEvaluator.evaluate(
            request: request,
            payload: .text("a"),
            environment: ["seed": "1"],
            context: ["keep": "k"]
        )
        XCTAssertEqual(first?.environment["seed"], "1", "原有环境变量保留")
        XCTAssertEqual(first?.environment["last"], "none|a")
        XCTAssertEqual(first?.environmentMutations.map(\.key), ["last"])
        XCTAssertEqual(first?.context["keep"], "k")
        XCTAssertEqual(first?.context["count"], "1")

        // 第二条消息把第一条的 environment / context 传进去：脚本读到上一条写的 last
        let secondRequest = socketRequest(postScript: """
        pm.test('sees first', function () {
          pm.expect(pm.environment.get('last')).to.eql('none|a');
          pm.expect(pm.environment.get('last')).to.include('a');
        });
        pm.test('count is 1', function () {
          pm.expect(Number(pm.globals.get('count'))).to.eql(1);
        });
        pm.environment.set('last', pm.environment.get('last') + '|' + pm.response.text());
        pm.globals.set('count', String(Number(pm.globals.get('count') || 0) + 1));
        """)
        let second = WebSocketMessageEvaluator.evaluate(
            request: secondRequest,
            payload: .text("b"),
            environment: first?.environment ?? [:],
            context: first?.context ?? [:]
        )
        XCTAssertEqual(second?.assertions.map(\.passed), [true, true])
        XCTAssertEqual(second?.environment["last"], "none|a|b")
        XCTAssertEqual(second?.context["count"], "2")
    }

    func testCollectionVariablesAreReadOnlySnapshotPassedThrough() {
        let request = socketRequest(postScript: """
        pm.test('collection var', function () {
          pm.expect(pm.collectionVariables.get('base')).to.eql('ws://host');
        });
        console.log(String(pm.collectionVariables.get('base')));
        """)
        let result = WebSocketMessageEvaluator.evaluate(
            request: request,
            payload: .text("x"),
            collectionVariables: ["base": "ws://host"]
        )
        XCTAssertEqual(result?.assertions.map(\.passed), [true])
        XCTAssertEqual(result?.logs, ["ws://host"])
    }

    // MARK: - 二进制 / 没配置 / 前缀截断

    func testBinaryPayloadIsSkippedEvenWithScriptConfigured() {
        let request = socketRequest(postScript: "throw new Error('should not run');")
        let result = WebSocketMessageEvaluator.evaluate(
            request: request,
            payload: .binary(byteCount: 1024)
        )
        XCTAssertNil(result, "二进制消息不跑脚本 / 断言")
    }

    func testNoConfigurationReturnsNilWithoutRunningScript() {
        let result = WebSocketMessageEvaluator.evaluate(request: socketRequest(), payload: .text("hello"))
        XCTAssertNil(result)
    }

    func testMessageTextIsTruncatedToResponseBodyByteLimitWithoutSplittingUTF8() {
        let limits = ScriptLimits(responseBodyByteLimit: 5)
        let request = socketRequest(postScript: """
        pm.test('prefix only', function () {
          pm.expect(pm.response.text()).to.eql('ab中');
        });
        console.log(pm.response.text());
        console.log(String(pm.response.size().body));
        """)
        // "ab中c" = 61 62 E4 B8 AD 63（6 字节）：上限 5 字节只能装下 "ab中"（5 字节），不能劈开「中」
        let result = WebSocketMessageEvaluator.evaluate(
            request: request,
            payload: .text("ab中c"),
            limits: limits
        )
        XCTAssertEqual(result?.assertions.map(\.passed), [true], "前缀按完整 UTF-8 字符截断")
        XCTAssertEqual(result?.logs, ["ab中", "6"], "size().body 仍是完整消息字节数")
    }

    func testTruncatedMessageMakesPmResponseJsonThrowInsideTest() {
        let limits = ScriptLimits(responseBodyByteLimit: 4)
        let request = socketRequest(postScript: """
        pm.test('truncated json', function () { pm.response.json(); });
        """)
        let result = WebSocketMessageEvaluator.evaluate(
            request: request,
            payload: .text("{\"a\":12345}"),
            limits: limits
        )
        XCTAssertEqual(result?.assertions.map(\.passed), [false])
        XCTAssertTrue(result?.assertions.first?.message.contains("截断") ?? false)
    }

    func testPrefixTextHandlesEdgeCases() {
        XCTAssertEqual(WebSocketMessageEvaluator.prefixText("hello", byteLimit: 64), "hello")
        XCTAssertEqual(WebSocketMessageEvaluator.prefixText("hello", byteLimit: 5), "hello")
        XCTAssertEqual(WebSocketMessageEvaluator.prefixText("hello", byteLimit: 3), "hel")
        XCTAssertEqual(WebSocketMessageEvaluator.prefixText("hello", byteLimit: 0), "")
        XCTAssertEqual(WebSocketMessageEvaluator.prefixText("hello", byteLimit: -1), "")
        XCTAssertEqual(WebSocketMessageEvaluator.prefixText("中文字", byteLimit: 2), "", "2 字节装不下一个 3 字节汉字")
        XCTAssertEqual(WebSocketMessageEvaluator.prefixText("中文字", byteLimit: 4), "中")
        XCTAssertEqual(WebSocketMessageEvaluator.prefixText("a😀b", byteLimit: 5), "a😀", "4 字节 emoji 不劈开")
        XCTAssertEqual(WebSocketMessageEvaluator.prefixText("", byteLimit: 10), "")
    }
}
