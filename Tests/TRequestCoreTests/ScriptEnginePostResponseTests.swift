import XCTest
@testable import TRequestCore

final class ScriptEnginePostResponseTests: XCTestCase {

    private let jsonBody = """
    {"code":200,"data":{"token":"abc-123","items":[{"id":1},{"id":2}]}}
    """

    private func snapshot(
        status: Int = 200,
        headers: [String: String] = ["Content-Type": "application/json", "X-Test": "yes"],
        durationMs: Double = 123,
        body: String = "{\"ok\":true,\"code\":200,\"data\":{\"token\":\"abc-123\",\"items\":[{\"id\":1},{\"id\":2}]}}"
    ) -> ScriptResponseSnapshot {
        ScriptResponseSnapshot(
            statusCode: status,
            headers: headers,
            durationMs: durationMs,
            bodyText: body
        )
    }

    private func makeBody(_ data: Data) throws -> ResponseBody {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tr-script-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try ResponseBody(data: data, directory: directory)
    }

    // MARK: - response 对象

    func testResponseObjectReadsStatusHeadersBodyAndDuration() {
        let response = ScriptResponseSnapshot(
            statusCode: 201,
            headers: ["Content-Type": "application/json; charset=utf-8", "X-Test": "yes"],
            durationMs: 123.5,
            bodyText: "{\"ok\":true}"
        )
        let script = """
        console.log(response.status);
        console.log(response.getHeader("content-type"));
        console.log(response.getHeader("X-Missing"));
        console.log(response.body);
        console.log(response.bodyByteCount);
        console.log(response.bodyTruncated);
        console.log(response.durationMs);
        console.log(response.headers["X-Test"]);
        console.log(typeof request);
        """
        let result = ScriptEngine.runPostResponse(script: script, response: response)
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, [
            "201",
            "application/json; charset=utf-8",
            "null",
            "{\"ok\":true}",
            "11",
            "false",
            "123.5",
            "yes",
            "undefined"
        ])
    }

    func testRequestObjectIsAbsentInPostResponse() {
        let result = ScriptEngine.runPostResponse(
            script: "console.log(typeof request + \",\" + typeof response);",
            response: snapshot()
        )
        XCTAssertNil(result.error)
        XCTAssertEqual(result.logs, ["undefined,object"])
    }

    func testResponseIsAbsentInPreRequest() {
        let result = ScriptEngine.runPreRequest(
            script: "console.log(typeof response);",
            request: ScriptRequest(method: "GET", url: "https://api.example.com")
        )
        XCTAssertNil(result.error)
        XCTAssertEqual(result.logs, ["undefined"])
    }

    // MARK: - 提取字段到上下文

    func testExtractFieldsIntoContextVariable() {
        let script = """
        var parsed = JSON.parse(response.body);
        context.set("token", parsed.data.token);
        context.set("firstItemId", parsed.data.items[0].id);
        console.log("extracted");
        """
        let result = ScriptEngine.runPostResponse(
            script: script,
            response: snapshot(status: 200, body: jsonBody),
            context: ["previous": "keep"]
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["extracted"])
        XCTAssertEqual(result.context, ["previous": "keep", "token": "abc-123", "firstItemId": "1"])
        XCTAssertEqual(result.contextMutations, [
            .set(key: "token", value: "abc-123"),
            .set(key: "firstItemId", value: "1")
        ])
    }

    func testEnvCanAlsoBeModifiedInPostResponse() {
        let result = ScriptEngine.runPostResponse(
            script: "env.set(\"lastToken\", \"t-9\");",
            response: snapshot(),
            environment: ["baseUrl": "https://a.example.com"]
        )
        XCTAssertNil(result.error)
        XCTAssertEqual(result.environment, ["baseUrl": "https://a.example.com", "lastToken": "t-9"])
        XCTAssertEqual(result.environmentMutations, [.set(key: "lastToken", value: "t-9")])
    }

    // MARK: - assert.*

    func testAssertStatusAndIsOk() {
        let script = """
        console.log(assert.status(200));
        console.log(assert.isOk());
        console.log(assert.status());
        assert.status(404);
        console.log(assert.isOk() && assert.status(200));
        """
        let result = ScriptEngine.runPostResponse(script: script, response: snapshot(status: 200))
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.logs, ["true", "true", "true", "true"])
        XCTAssertEqual(result.assertions.count, 6)
        XCTAssertEqual(result.assertions[0].name, "status")
        XCTAssertEqual(result.assertions[0].kind, .statusEquals)
        XCTAssertTrue(result.assertions[0].passed)
        XCTAssertEqual(result.assertions[0].actual, "200")
        XCTAssertEqual(result.assertions[0].expected, "200")
        XCTAssertEqual(result.assertions[1].kind, .statusIsOk)
        XCTAssertTrue(result.assertions[1].passed)
        XCTAssertEqual(result.assertions[2].kind, .statusIsOk)
        XCTAssertTrue(result.assertions[2].passed)
        XCTAssertEqual(result.assertions[3].kind, .statusEquals)
        XCTAssertFalse(result.assertions[3].passed)
        XCTAssertTrue(result.assertions[3].message.contains("404") && result.assertions[3].message.contains("200"))
        XCTAssertTrue(result.assertions[4].passed)
        XCTAssertEqual(result.assertions[5].passed, true)
        XCTAssertEqual(result.assertions[5].kind, .statusEquals)
    }

    func testAssertStatusIsOkFailsForServerError() {
        let result = ScriptEngine.runPostResponse(script: "assert.isOk();", response: snapshot(status: 500))
        XCTAssertNil(result.error)
        XCTAssertEqual(result.assertions.count, 1)
        XCTAssertFalse(result.assertions[0].passed)
        XCTAssertEqual(result.assertions[0].actual, "500")
        XCTAssertTrue(result.assertions[0].message.contains("不是 2xx"))
    }

    func testAssertJsonPathExistenceAndEquality() {
        let script = """
        assert.jsonPath("$.data.token");
        assert.jsonPath("$.data.missing");
        assert.jsonPath("$.data.token", "abc-123");
        assert.jsonPath("$.code", 200);
        assert.jsonPath("$.code", "200");
        assert.jsonPath("$.code", 201);
        assert.jsonPath("$.data.items[*].id", 2);
        assert.jsonPath("$.data.items[0].id", 1);
        """
        let result = ScriptEngine.runPostResponse(script: script, response: snapshot(body: jsonBody))
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.assertions.map(\.passed), [true, false, true, true, true, false, true, true])
        XCTAssertEqual(result.assertions[0].kind, .jsonPathExists)
        XCTAssertEqual(result.assertions[0].name, "jsonPath($.data.token)")
        XCTAssertEqual(result.assertions[0].path, "$.data.token")
        XCTAssertEqual(result.assertions[2].kind, .jsonPathEquals)
        XCTAssertEqual(result.assertions[2].actual, "abc-123")
        XCTAssertEqual(result.assertions[2].expected, "abc-123")
        XCTAssertEqual(result.assertions[5].actual, "200")
        XCTAssertEqual(result.assertions[5].expected, "201")
        XCTAssertEqual(result.assertions[6].actual, "2")
    }

    func testAssertJsonPathFailsGracefullyOnInvalidJSONAndEmptyBody() {
        let invalid = ScriptEngine.runPostResponse(
            script: "assert.jsonPath(\"$.a\"); console.log(\"after\");",
            response: snapshot(body: "<html>not json</html>")
        )
        XCTAssertNil(invalid.error)
        XCTAssertEqual(invalid.logs, ["after"])
        XCTAssertEqual(invalid.assertions.count, 1)
        XCTAssertFalse(invalid.assertions[0].passed)
        XCTAssertTrue(invalid.assertions[0].message.contains("不是合法 JSON"), invalid.assertions[0].message)

        let empty = ScriptEngine.runPostResponse(script: "assert.jsonPath(\"$.a\");", response: snapshot(body: ""))
        XCTAssertFalse(empty.assertions[0].passed)
        XCTAssertTrue(empty.assertions[0].message.contains("响应体为空"), empty.assertions[0].message)

        let badPath = ScriptEngine.runPostResponse(script: "assert.jsonPath(\"$.a[\");", response: snapshot(body: "{\"a\":1}"))
        XCTAssertNil(badPath.error)
        XCTAssertFalse(badPath.assertions[0].passed)
        XCTAssertTrue(badPath.assertions[0].message.contains("JSONPath 无效"), badPath.assertions[0].message)
    }

    func testAssertResponseTimeThreshold() {
        let result = ScriptEngine.runPostResponse(
            script: "assert.responseTime(150); assert.responseTime(100);",
            response: snapshot(durationMs: 123)
        )
        XCTAssertNil(result.error)
        XCTAssertEqual(result.assertions.map(\.passed), [true, false])
        XCTAssertEqual(result.assertions[0].kind, .responseTime)
        XCTAssertEqual(result.assertions[0].actual, "123 ms")
        XCTAssertEqual(result.assertions[0].expected, "≤ 150 ms")
        XCTAssertTrue(result.assertions[1].message.contains("超过阈值"))
    }

    func testAssertHeaderExistenceAndValue() {
        let script = """
        assert.header("X-Test");
        assert.header("x-test", "yes");
        assert.header("X-Test", "no");
        assert.header("X-Missing");
        """
        let result = ScriptEngine.runPostResponse(script: script, response: snapshot())
        XCTAssertNil(result.error)
        XCTAssertEqual(result.assertions.map(\.passed), [true, true, false, false])
        XCTAssertEqual(result.assertions[0].kind, .headerExists)
        XCTAssertEqual(result.assertions[0].name, "header(X-Test)")
        XCTAssertEqual(result.assertions[1].kind, .headerEquals)
        XCTAssertEqual(result.assertions[1].actual, "yes")
        XCTAssertEqual(result.assertions[1].expected, "yes")
        XCTAssertEqual(result.assertions[3].kind, .headerExists)
    }

    func testAssertBodyContains() {
        let result = ScriptEngine.runPostResponse(
            script: "assert.bodyContains(\"abc-123\"); assert.bodyContains(\"missing\");",
            response: snapshot(body: jsonBody)
        )
        XCTAssertNil(result.error)
        XCTAssertEqual(result.assertions.map(\.passed), [true, false])
        XCTAssertEqual(result.assertions[0].kind, .bodyContains)
        XCTAssertEqual(result.assertions[1].name, "bodyContains(missing)")
        XCTAssertTrue(result.assertions[1].message.contains("不包含"))
    }

    func testAssertFailAndFailedAssertionDoesNotStopScript() {
        let script = """
        assert.fail("手动失败原因");
        assert.status(500);
        context.set("ranToEnd", "yes");
        assert.status(200);
        console.log("finished");
        """
        let result = ScriptEngine.runPostResponse(script: script, response: snapshot(status: 200))
        XCTAssertNil(result.error)
        XCTAssertEqual(result.logs, ["finished"])
        XCTAssertEqual(result.context["ranToEnd"], "yes")
        XCTAssertEqual(result.assertions.count, 3)
        XCTAssertEqual(result.assertions[0].kind, .fail)
        XCTAssertEqual(result.assertions[0].message, "手动失败原因")
        XCTAssertEqual(result.assertions.map(\.passed), [false, false, true])
        XCTAssertEqual(result.failedAssertions.count, 2)
        XCTAssertTrue(result.hasFailedAssertions)
    }

    func testAssertMisuseThrowsHostError() {
        let badStatus = ScriptEngine.runPostResponse(script: "assert.status('abc');", response: snapshot())
        XCTAssertEqual(badStatus.error?.kind, .runtime)
        XCTAssertTrue(badStatus.error?.message.contains("整数状态码") ?? false, badStatus.error?.message ?? "")

        let badTime = ScriptEngine.runPostResponse(script: "assert.responseTime(0);", response: snapshot())
        XCTAssertEqual(badTime.error?.kind, .runtime)

        let badBody = ScriptEngine.runPostResponse(script: "assert.bodyContains('');", response: snapshot())
        XCTAssertEqual(badBody.error?.kind, .runtime)
    }

    // MARK: - 响应体读取上限

    func testSnapshotReadsOnlyPrefixOfBigResponse() throws {
        let total = 300_000
        let text = String(repeating: "a", count: total)
        let body = try makeBody(Data(text.utf8))

        let snapshot = ScriptResponseSnapshot(response: makeResponse(body: body), bodyByteLimit: 1024)
        XCTAssertEqual(snapshot.bodyText.count, 1024)
        XCTAssertTrue(snapshot.bodyTruncated)
        XCTAssertTrue(snapshot.bodyIsText)
        XCTAssertEqual(snapshot.bodyByteCount, total)
        XCTAssertLessThanOrEqual(body.totalBytesRead, 1024, "只应读上限内的字节，不整份读")
    }

    func testSnapshotDefaultLimitIs64KB() throws {
        let total = 200_000
        let text = String(repeating: "b", count: total)
        let body = try makeBody(Data(text.utf8))

        let snapshot = ScriptResponseSnapshot(response: makeResponse(body: body))
        XCTAssertEqual(snapshot.bodyText.count, ScriptLimits.defaultResponseBodyByteLimit)
        XCTAssertEqual(snapshot.bodyText.count, 64 * 1024)
        XCTAssertTrue(snapshot.bodyTruncated)
        XCTAssertEqual(snapshot.bodyByteCount, total)
        XCTAssertLessThanOrEqual(body.totalBytesRead, 64 * 1024)
    }

    func testLargeResponseBodyContainsOnlySearchesPrefix() throws {
        let prefix = String(repeating: "a", count: 70_000)
        let body = try makeBody(Data((prefix + "NEEDLE-IN-TAIL").utf8))
        let snapshot = ScriptResponseSnapshot(response: makeResponse(body: body))

        let result = ScriptEngine.runPostResponse(
            script: "assert.bodyContains(\"aaa\"); assert.bodyContains(\"NEEDLE-IN-TAIL\"); assert.jsonPath(\"$.x\");",
            response: snapshot
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.assertions[0].passed, true)
        XCTAssertEqual(result.assertions[1].passed, false)
        XCTAssertTrue(result.assertions[1].message.contains("前一段"), result.assertions[1].message)
        // 截断的响应体解析 JSON 失败，提示里带截断说明
        XCTAssertEqual(result.assertions[2].passed, false)
        XCTAssertTrue(result.assertions[2].message.contains("可能不完整"), result.assertions[2].message)
        XCTAssertLessThanOrEqual(body.totalBytesRead, 64 * 1024)
    }

    func testBinaryResponseBodyIsNotText() throws {
        let body = try makeBody(Data([0x00, 0x01, 0x02, 0xFF, 0x00]))
        let snapshot = ScriptResponseSnapshot(response: makeResponse(body: body, contentType: "application/octet-stream"))
        XCTAssertFalse(snapshot.bodyIsText)
        XCTAssertEqual(snapshot.bodyText, "")
        XCTAssertEqual(snapshot.bodyByteCount, 5)

        let result = ScriptEngine.runPostResponse(
            script: "console.log(response.body.length); assert.bodyContains('x'); assert.jsonPath('$.a');",
            response: snapshot
        )
        XCTAssertNil(result.error)
        XCTAssertEqual(result.logs, ["0"])
        XCTAssertEqual(result.assertions[0].passed, false)
        XCTAssertTrue(result.assertions[0].message.contains("不是可解码的 UTF-8 文本"), result.assertions[0].message)
        XCTAssertFalse(result.assertions[1].passed)
        XCTAssertTrue(result.assertions[1].message.contains("无法解析 JSON"), result.assertions[1].message)
    }

    // MARK: - HTTPResponse 入口 / 超时

    func testRunPostResponseWithHTTPResponseOverload() throws {
        let body = try makeBody(Data("{\"hello\":\"world\"}".utf8))
        let response = HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: body,
            durationMs: 42.5,
            finalURL: URL(string: "https://api.example.com/hello")
        )
        let result = ScriptEngine.runPostResponse(
            script: """
            assert.status(200);
            assert.jsonPath("$.hello", "world");
            assert.header("Content-Type", "application/json");
            assert.responseTime(1000);
            context.set("greeting", JSON.parse(response.body).hello);
            """,
            response: response,
            limits: ScriptLimits(responseBodyByteLimit: 16 * 1024)
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.assertions.count, 4)
        XCTAssertTrue(result.assertions.allSatisfy(\.passed))
        XCTAssertEqual(result.context["greeting"], "world")
        XCTAssertLessThanOrEqual(body.totalBytesRead, 16 * 1024)

        let viaInput = ScriptEngine.runPostResponse(PostResponseScriptInput(
            script: "console.log(response.status);",
            response: ScriptResponseSnapshot(response: response)
        ))
        XCTAssertEqual(viaInput.logs, ["200"])
    }

    func testPostResponseScriptTimesOut() throws {
        try XCTSkipUnless(ScriptEngine.supportsExecutionTimeout, "当前系统没有超时符号，跳过死循环测试")
        let result = ScriptEngine.runPostResponse(
            script: "context.set('before', '1');\nwhile (true) {}\n",
            response: snapshot(),
            limits: ScriptLimits(timeoutMs: 150)
        )
        XCTAssertEqual(result.error?.kind, .timeout)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.context["before"], "1")
    }
}

private extension ScriptEnginePostResponseTests {
    func makeResponse(body: ResponseBody, contentType: String = "text/plain") -> HTTPResponse {
        HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": contentType],
            body: body,
            durationMs: 10,
            finalURL: nil
        )
    }
}
