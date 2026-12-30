import XCTest
@testable import TRequestCore

final class AssertionRunnerTests: XCTestCase {

    private let jsonBody = """
    {"code":200,"message":"ok","data":{"token":"abc","items":[{"id":1},{"id":2}]}}
    """

    private func snapshot(
        status: Int = 200,
        headers: [String: String] = ["Content-Type": "application/json", "X-Request-Id": "r-1"],
        durationMs: Double = 100,
        body: String? = nil
    ) -> ScriptResponseSnapshot {
        ScriptResponseSnapshot(
            statusCode: status,
            headers: headers,
            durationMs: durationMs,
            bodyText: body ?? jsonBody
        )
    }

    // MARK: - 各 kind

    func testStatusEquals() {
        let pass = AssertionRunner.run([AssertionRule(type: .statusEquals, status: 200)], against: snapshot(status: 200))
        XCTAssertEqual(pass.count, 1)
        XCTAssertTrue(pass[0].passed)
        XCTAssertEqual(pass[0].kind, .statusEquals)
        XCTAssertEqual(pass[0].name, "statusEquals")
        XCTAssertEqual(pass[0].actual, "200")
        XCTAssertEqual(pass[0].expected, "200")

        let fail = AssertionRunner.run([AssertionRule(type: .statusEquals, status: 201)], against: snapshot(status: 200))
        XCTAssertFalse(fail[0].passed)
        XCTAssertTrue(fail[0].message.contains("200") && fail[0].message.contains("201"))
    }

    func testStatusInRangeIsInclusive() {
        let rules = [AssertionRule(type: .statusInRange, minStatus: 200, maxStatus: 299)]
        XCTAssertTrue(AssertionRunner.run(rules, against: snapshot(status: 200))[0].passed)
        XCTAssertTrue(AssertionRunner.run(rules, against: snapshot(status: 299))[0].passed)
        let low = AssertionRunner.run(rules, against: snapshot(status: 199))[0]
        XCTAssertFalse(low.passed)
        XCTAssertEqual(low.expected, "200...299")
        XCTAssertEqual(low.actual, "199")
        XCTAssertFalse(AssertionRunner.run(rules, against: snapshot(status: 300))[0].passed)
    }

    func testJsonPathExists() {
        let rules = [AssertionRule(type: .jsonPathExists, path: "$.data.token")]
        let pass = AssertionRunner.run(rules, against: snapshot())[0]
        XCTAssertTrue(pass.passed)
        XCTAssertEqual(pass.kind, .jsonPathExists)
        XCTAssertEqual(pass.actual, "abc")
        XCTAssertEqual(pass.path, "$.data.token")

        let fail = AssertionRunner.run([AssertionRule(type: .jsonPathExists, path: "$.data.nope")], against: snapshot())[0]
        XCTAssertFalse(fail.passed)
        XCTAssertTrue(fail.message.contains("没有匹配到任何值"))
    }

    func testJsonPathEqualsWithNumberAndStringCoercion() {
        let numberRule = AssertionRule(type: .jsonPathEquals, path: "$.code", expected: "200")
        XCTAssertTrue(AssertionRunner.run([numberRule], against: snapshot())[0].passed)

        let stringRule = AssertionRule(type: .jsonPathEquals, path: "$.message", expected: "ok")
        let pass = AssertionRunner.run([stringRule], against: snapshot())[0]
        XCTAssertTrue(pass.passed)
        XCTAssertEqual(pass.kind, .jsonPathEquals)
        XCTAssertEqual(pass.actual, "ok")
        XCTAssertEqual(pass.expected, "ok")

        // 数组通配：有任意一个匹配即通过
        let wildcard = AssertionRule(type: .jsonPathEquals, path: "$.data.items[*].id", expected: "2")
        XCTAssertTrue(AssertionRunner.run([wildcard], against: snapshot())[0].passed)

        let wrong = AssertionRule(type: .jsonPathEquals, path: "$.code", expected: "201")
        let fail = AssertionRunner.run([wrong], against: snapshot())[0]
        XCTAssertFalse(fail.passed)
        XCTAssertEqual(fail.actual, "200")
        XCTAssertEqual(fail.expected, "201")
        XCTAssertTrue(fail.message.contains("期望 201"))
    }

    func testJsonPathOnNonJSONBody() {
        let render = snapshot(body: "<html>nope</html>")
        let outcome = AssertionRunner.run([AssertionRule(type: .jsonPathExists, path: "$.code")], against: render)[0]
        XCTAssertFalse(outcome.passed)
        XCTAssertTrue(outcome.message.contains("不是合法 JSON"), outcome.message)
    }

    func testHeaderExistsAndEquals() {
        let exists = AssertionRunner.run([AssertionRule(type: .headerExists, header: "content-type")], against: snapshot())[0]
        XCTAssertTrue(exists.passed)
        XCTAssertEqual(exists.kind, .headerExists)
        XCTAssertEqual(exists.actual, "application/json")

        let hidden = AssertionRunner.run([AssertionRule(type: .headerExists, header: "X-Nope")], against: snapshot())[0]
        XCTAssertFalse(hidden.passed)

        let equals = AssertionRule(type: .headerEquals, expected: "r-1", header: "x-request-id")
        let pass = AssertionRunner.run([equals], against: snapshot())[0]
        XCTAssertTrue(pass.passed)
        XCTAssertEqual(pass.kind, .headerEquals)

        let mismatch = AssertionRule(type: .headerEquals, expected: "r-2", header: "X-Request-Id")
        let fail = AssertionRunner.run([mismatch], against: snapshot())[0]
        XCTAssertFalse(fail.passed)
        XCTAssertEqual(fail.actual, "r-1")

        let missing = AssertionRule(type: .headerEquals, expected: "x", header: "X-Missing")
        let missingOutcome = AssertionRunner.run([missing], against: snapshot())[0]
        XCTAssertFalse(missingOutcome.passed)
        XCTAssertNil(missingOutcome.actual)
    }

    func testResponseTimeLessThanBoundary() {
        let rule = AssertionRule(type: .responseTime, maxMs: 100)
        let pass = AssertionRunner.run([rule], against: snapshot(durationMs: 100))[0]
        XCTAssertTrue(pass.passed, "等于阈值算通过（不超过阈值）")
        XCTAssertEqual(pass.kind, .responseTime)
        XCTAssertEqual(pass.expected, "≤ 100 ms")

        let fail = AssertionRunner.run([rule], against: snapshot(durationMs: 100.5))[0]
        XCTAssertFalse(fail.passed)
        XCTAssertTrue(fail.message.contains("超过阈值"))
        XCTAssertEqual(fail.actual, "100.5 ms")
    }

    func testBodyContains() {
        let pass = AssertionRunner.run([AssertionRule(type: .bodyContains, text: "abc")], against: snapshot())[0]
        XCTAssertTrue(pass.passed)
        XCTAssertEqual(pass.kind, .bodyContains)

        let fail = AssertionRunner.run([AssertionRule(type: .bodyContains, text: "zzz")], against: snapshot())[0]
        XCTAssertFalse(fail.passed)
        XCTAssertTrue(fail.message.contains("不包含"))
    }

    func testFailRule() {
        let outcome = AssertionRunner.run([AssertionRule(type: .fail, text: "环境不对")], against: snapshot())[0]
        XCTAssertFalse(outcome.passed)
        XCTAssertEqual(outcome.kind, .fail)
        XCTAssertEqual(outcome.message, "环境不对")
    }

    func testStatusIsOkRule() {
        XCTAssertTrue(AssertionRunner.run([AssertionRule(type: .statusIsOk)], against: snapshot(status: 204))[0].passed)
        XCTAssertFalse(AssertionRunner.run([AssertionRule(type: .statusIsOk)], against: snapshot(status: 302))[0].passed)
    }

    // MARK: - 过滤 / 命名 / 容错

    func testDisabledRulesAreSkipped() {
        let rules = [
            AssertionRule(type: .statusEquals, enabled: false, status: 500),
            AssertionRule(type: .statusEquals, enabled: true, status: 200),
            AssertionRule(type: .bodyContains, enabled: false, text: "nope")
        ]
        let outcomes = AssertionRunner.run(rules, against: snapshot())
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertTrue(outcomes[0].passed)
    }

    func testCustomNameAndDefaultName() {
        let custom = AssertionRule(type: .statusEquals, name: "登录接口返回 200", status: 200)
        XCTAssertEqual(AssertionRunner.run([custom], against: snapshot())[0].name, "登录接口返回 200")

        let blank = AssertionRule(type: .bodyContains, name: "   ", text: "abc")
        XCTAssertEqual(AssertionRunner.run([blank], against: snapshot())[0].name, "bodyContains")
    }

    func testMissingParametersProduceFailureOutcomes() {
        let rules = [
            AssertionRule(type: .statusEquals),
            AssertionRule(type: .statusInRange, minStatus: 200),
            AssertionRule(type: .jsonPathExists),
            AssertionRule(type: .jsonPathEquals, path: "$.code"),
            AssertionRule(type: .headerExists),
            AssertionRule(type: .headerEquals, header: "Content-Type"),
            AssertionRule(type: .responseTime),
            AssertionRule(type: .responseTime, maxMs: 0),
            AssertionRule(type: .bodyContains, text: "")
        ]
        let outcomes = AssertionRunner.run(rules, against: snapshot())
        XCTAssertEqual(outcomes.count, rules.count)
        XCTAssertTrue(outcomes.allSatisfy { !$0.passed })
        XCTAssertTrue(outcomes[0].message.contains("缺少 status 参数"))
        XCTAssertTrue(outcomes[1].message.contains("缺少 minStatus / maxStatus"))
        XCTAssertTrue(outcomes[2].message.contains("缺少 path 参数"))
        XCTAssertTrue(outcomes[3].message.contains("缺少 expected 参数"))
        XCTAssertTrue(outcomes[4].message.contains("缺少 header 参数"))
        XCTAssertTrue(outcomes[5].message.contains("缺少 expected 参数"))
        XCTAssertTrue(outcomes[6].message.contains("缺少有效的 maxMs 参数"))
        XCTAssertTrue(outcomes[7].message.contains("缺少有效的 maxMs 参数"))
        XCTAssertTrue(outcomes[8].message.contains("缺少 text 参数"))
    }

    func testUnknownTypeProducesFailureOutcome() throws {
        let json = """
        [
          { "id": "11111111-1111-1111-1111-111111111111", "type": "futureAssertion", "enabled": true },
          { "type": "statusEquals", "status": 200 }
        ]
        """
        let rules = try JSONDecoder().decode([AssertionRule].self, from: Data(json.utf8))
        XCTAssertEqual(rules[0].type, .unknown("futureAssertion"))
        XCTAssertEqual(rules[1].type, .statusEquals)
        let outcomes = AssertionRunner.run(rules, against: snapshot())
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertFalse(outcomes[0].passed)
        XCTAssertTrue(outcomes[0].message.contains("不支持的断言类型「futureAssertion」"))
        XCTAssertEqual(outcomes[0].name, "futureAssertion")
        XCTAssertTrue(outcomes[1].passed)
    }

    // MARK: - Codable

    func testRuleCodableRoundTrip() throws {
        let id = UUID()
        let rule = AssertionRule(
            id: id,
            type: .jsonPathEquals,
            name: "token 正确",
            enabled: true,
            status: nil,
            minStatus: nil,
            maxStatus: nil,
            path: "$.data.token",
            expected: "abc",
            header: nil,
            maxMs: nil,
            text: nil
        )
        let data = try JSONEncoder().encode(rule)
        let decoded = try JSONDecoder().decode(AssertionRule.self, from: data)
        XCTAssertEqual(decoded, rule)
        XCTAssertEqual(decoded.id, id)

        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.contains("\"type\":\"jsonPathEquals\""))
        XCTAssertTrue(json.contains("\"path\":\"$.data.token\""))
    }

    func testRuleTolerantDecoding() throws {
        let json = """
        {
          "type": "responseTimeLessThan",
          "maxMs": 500,
          "unknownField": "ignored",
          "id": "not-a-uuid"
        }
        """
        let rule = try JSONDecoder().decode(AssertionRule.self, from: Data(json.utf8))
        XCTAssertEqual(rule.type, .responseTime)
        XCTAssertEqual(rule.maxMs, 500)
        XCTAssertTrue(rule.enabled, "缺 enabled 默认 true")
        XCTAssertNil(rule.name)
        XCTAssertNotNil(rule.id, "非法 uuid 回退成新的")

        // 缺 type 的规则不崩，类型是 unknown("")
        let missingType = try JSONDecoder().decode(AssertionRule.self, from: Data("{}".utf8))
        XCTAssertEqual(missingType.type, .unknown(""))
        XCTAssertTrue(missingType.enabled)
    }

    func testResponseTimeLessThanAliasEncodesAsResponseTime() throws {
        let rule = try JSONDecoder().decode(AssertionRule.self, from: Data("{\"type\":\"responseTimeLessThan\",\"maxMs\":300}".utf8))
        let data = try JSONEncoder().encode(rule)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(json.contains("\"type\":\"responseTime\""), json)
    }

    func testAssertionOutcomeCodableRoundTrip() throws {
        let outcome = AssertionOutcome(
            name: "jsonPath($.code)",
            kind: .jsonPathEquals,
            passed: false,
            message: "值为 200，期望 201",
            actual: "200",
            expected: "201",
            path: "$.code"
        )
        let data = try JSONEncoder().encode(outcome)
        let decoded = try JSONDecoder().decode(AssertionOutcome.self, from: data)
        XCTAssertEqual(decoded, outcome)
    }

    // MARK: - HTTPResponse 入口

    func testRunnerAgainstHTTPResponseReadsOnlyPrefix() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tr-script-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let prefix = "{\"head\":\""
        let tail = "\"}"
        let filler = String(repeating: "x", count: 100_000)
        let body = try ResponseBody(data: Data((prefix + filler + tail).utf8), directory: directory)
        let response = HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "application/json"],
            body: body,
            durationMs: 20,
            finalURL: nil
        )
        let rules = [
            AssertionRule(type: .statusEquals, status: 200),
            AssertionRule(type: .jsonPathExists, path: "$.head"),
            AssertionRule(type: .jsonPathExists, path: "$.tail")
        ]
        let outcomes = AssertionRunner.run(rules, against: response, bodyByteLimit: 2048)
        XCTAssertEqual(outcomes.map(\.passed), [true, false, false])
        XCTAssertTrue(outcomes[1].message.contains("可能不完整"), outcomes[1].message)
        XCTAssertLessThanOrEqual(body.totalBytesRead, 2048, "声明式断言也只读响应体前缀")
    }
}
