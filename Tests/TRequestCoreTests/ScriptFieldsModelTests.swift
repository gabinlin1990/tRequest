import XCTest
@testable import TRequestCore

/// `APIRequest` 的脚本 / 断言字段与 `ProjectLocalState.contextVariables` 的 Codable 容错。
final class ScriptFieldsModelTests: XCTestCase {

    // MARK: - APIRequest

    func testLegacyRequestJSONDecodesWithEmptyScriptsAndAssertions() throws {
        let legacy = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "老请求",
          "method": "GET",
          "url": "https://api.test/x",
          "queryItems": [],
          "headers": [],
          "body": { "kind": "none" },
          "auth": { "kind": "none" },
          "someFutureField": { "ignored": true }
        }
        """
        let request = try JSONCoding.decode(APIRequest.self, from: Data(legacy.utf8))
        XCTAssertEqual(request.name, "老请求")
        XCTAssertEqual(request.preRequestScript, "")
        XCTAssertEqual(request.postResponseScript, "")
        XCTAssertTrue(request.assertions.isEmpty)
    }

    func testEmptyScriptsAndAssertionsAreOmittedFromEncodedJSON() throws {
        let request = APIRequest(name: "plain", method: .get, url: "https://api.test/x")
        let data = try JSONCoding.encode(request)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("preRequestScript"), "空脚本不该写进 JSON：\(text)")
        XCTAssertFalse(text.contains("postResponseScript"))
        XCTAssertFalse(text.contains("assertions"))
        // 旧字段照常
        XCTAssertTrue(text.contains("\"url\""))
    }

    func testRequestWithScriptsAndAssertionsRoundTrips() throws {
        let rule = AssertionRule(
            type: .jsonPathEquals,
            name: "token 存在且正确",
            enabled: true,
            path: "$.data.token",
            expected: "\"abc\""
        )
        let disabledRule = AssertionRule(type: .responseTime, name: "慢", enabled: false, maxMs: 300)
        let request = APIRequest(
            id: UUID(),
            name: "带脚本",
            method: .post,
            url: "https://api.test/login",
            headers: [KeyValueItem(key: "X-Trace", value: "1")],
            body: .rawJSON("{\"user\":\"alice\"}"),
            preRequestScript: "request.setHeader(\"X-Pre\", \"1\");",
            postResponseScript: "context.set(\"token\", JSON.parse(response.body).token);",
            assertions: [rule, disabledRule]
        )
        let data = try JSONCoding.encode(request)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("preRequestScript"))
        XCTAssertTrue(text.contains("postResponseScript"))
        XCTAssertTrue(text.contains("assertions"))

        let decoded = try JSONCoding.decode(APIRequest.self, from: data)
        XCTAssertEqual(decoded, request)
        XCTAssertEqual(decoded.assertions.map(\.id), [rule.id, disabledRule.id])
        XCTAssertEqual(decoded.assertions[1].maxMs, 300)
        XCTAssertEqual(decoded.assertions[1].enabled, false)
    }

    func testAssertionsDecodeToleratesBadEntriesAndBadFieldTypes() throws {
        let json = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "容错",
          "method": "POST",
          "url": "https://api.test/x",
          "preRequestScript": 123,
          "postResponseScript": null,
          "assertions": [
            "garbage",
            { "type": "statusEquals", "status": 201, "id": "33333333-3333-3333-3333-333333333333", "name": "201", "enabled": true },
            { "type": "someFutureKind", "unknownField": 1 }
          ]
        }
        """
        let request = try JSONCoding.decode(APIRequest.self, from: Data(json.utf8))
        XCTAssertEqual(request.preRequestScript, "", "类型不对的脚本字段回退空串，不崩")
        XCTAssertEqual(request.postResponseScript, "")
        XCTAssertEqual(request.assertions.count, 2, "坏条目跳过，好条目保留")
        XCTAssertEqual(request.assertions[0].type, .statusEquals)
        XCTAssertEqual(request.assertions[0].status, 201)
        XCTAssertEqual(request.assertions[0].id, UUID(uuidString: "33333333-3333-3333-3333-333333333333"))
        XCTAssertEqual(request.assertions[1].type, .unknown("someFutureKind"))
    }

    func testNonArrayAssertionsFallBackToEmpty() throws {
        let json = """
        { "name": "x", "url": "https://api.test", "assertions": { "type": "statusIsOk" } }
        """
        let request = try JSONCoding.decode(APIRequest.self, from: Data(json.utf8))
        XCTAssertTrue(request.assertions.isEmpty)
    }

    // MARK: - ProjectLocalState

    func testLocalStateRoundTripsContextVariablesWithSelectedEnvironment() throws {
        let envID = UUID()
        let state = ProjectLocalState(
            selectedEnvironmentID: envID,
            contextVariables: ["token": "abc", "userId": "42"]
        )
        let data = try JSONCoding.encode(state)
        let decoded = try JSONCoding.decode(ProjectLocalState.self, from: data)
        XCTAssertEqual(decoded, state)
        XCTAssertEqual(decoded.selectedEnvironmentID, envID)
        XCTAssertEqual(decoded.contextVariables, ["token": "abc", "userId": "42"])
    }

    func testLegacyLocalStateWithoutContextDecodesToEmptyContext() throws {
        let legacy = """
        { "schemaVersion": 1, "selectedEnvironmentID": "44444444-4444-4444-4444-444444444444" }
        """
        let state = try JSONCoding.decode(ProjectLocalState.self, from: Data(legacy.utf8))
        XCTAssertEqual(state.selectedEnvironmentID, UUID(uuidString: "44444444-4444-4444-4444-444444444444"))
        XCTAssertTrue(state.contextVariables.isEmpty)
    }

    func testLocalStateToleratesBadContextFieldTypes() throws {
        let badContext = """
        { "schemaVersion": 1, "contextVariables": ["a", "b"], "futureField": true }
        """
        let decoded = try JSONCoding.decode(ProjectLocalState.self, from: Data(badContext.utf8))
        XCTAssertNil(decoded.selectedEnvironmentID)
        XCTAssertTrue(decoded.contextVariables.isEmpty)

        let badEntries = """
        { "contextVariables": { "ok": "1", "nested": { "x": 1 }, "num": 3 } }
        """
        // 整张表类型不对（有非字符串值）→ 回退空表（不崩）
        let partial = try JSONCoding.decode(ProjectLocalState.self, from: Data(badEntries.utf8))
        XCTAssertTrue(partial.contextVariables.isEmpty)
    }
}
