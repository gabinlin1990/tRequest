import XCTest
@testable import TRequestCore

final class JSONPathTests: XCTestCase {

    private let sampleJSON = """
    {
      "code": 200,
      "message": "ok",
      "data": {
        "token": "abc-123",
        "items": [
          { "id": 1, "name": "first" },
          { "id": 2, "name": "second" }
        ],
        "flags": { "beta": true, "alpha": false },
        "nothing": null
      },
      "a-b": "dashed",
      "a.b": "dotted",
      "it's": "quoted"
    }
    """

    private func root() -> JSONPathValue {
        guard let value = JSONPathValue.parse(sampleJSON) else {
            XCTFail("样例 JSON 解析失败")
            return .null
        }
        return value
    }

    // MARK: - 基本路径

    func testDotPathAndBarePathAreEquivalent() throws {
        let value = root()
        let withDollar = try JSONPath.values(at: "$.data.token", in: value)
        let bare = try JSONPath.values(at: "data.token", in: value)
        XCTAssertEqual(withDollar, [.string("abc-123")])
        XCTAssertEqual(bare, withDollar)
    }

    func testRootOnlyReturnsWholeDocument() throws {
        let value = root()
        let result = try JSONPath.values(at: "$", in: value)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first, value)
    }

    func testArrayIndexAndRootIndex() throws {
        let value = root()
        XCTAssertEqual(try JSONPath.values(at: "$.data.items[0].name", in: value), [.string("first")])
        XCTAssertEqual(try JSONPath.values(at: "$.data.items[1].id", in: value), [.number(2)])

        let arrayRoot = JSONPathValue.array([.object(["x": .number(7)]), .object(["x": .number(8)])])
        XCTAssertEqual(try JSONPath.values(at: "$[0].x", in: arrayRoot), [.number(7)])
        XCTAssertEqual(try JSONPath.values(at: "[1].x", in: arrayRoot), [.number(8)])
    }

    func testNegativeIndexCountsFromEnd() throws {
        let value = root()
        XCTAssertEqual(try JSONPath.values(at: "$.data.items[-1].name", in: value), [.string("second")])
        XCTAssertTrue(try JSONPath.values(at: "$.data.items[-5]", in: value).isEmpty)
    }

    func testIndexOutOfRangeReturnsEmpty() throws {
        let value = root()
        XCTAssertTrue(try JSONPath.values(at: "$.data.items[9]", in: value).isEmpty)
        XCTAssertTrue(try JSONPath.values(at: "$.data.items[0].name.deeper", in: value).isEmpty)
    }

    func testQuotedKeysWithDashesDotsAndEscapes() throws {
        let value = root()
        XCTAssertEqual(try JSONPath.values(at: "$['a-b']", in: value), [.string("dashed")])
        XCTAssertEqual(try JSONPath.values(at: "$[\"a.b\"]", in: value), [.string("dotted")])
        XCTAssertEqual(try JSONPath.values(at: "$['it\\'s']", in: value), [.string("quoted")])
        XCTAssertEqual(try JSONPath.values(at: "$[ 'a-b' ]", in: value), [.string("dashed")])
    }

    func testWildcardOnArrayAndObject() throws {
        let value = root()
        let names = try JSONPath.values(at: "$.data.items[*].name", in: value)
        XCTAssertEqual(names, [.string("first"), .string("second")])

        let flags = try JSONPath.values(at: "$.data.flags.*", in: value)
        // 对象通配按 key 排序：alpha 在前、beta 在后
        XCTAssertEqual(flags, [.bool(false), .bool(true)])

        let items = try JSONPath.values(at: "$.data.items[*]", in: value)
        XCTAssertEqual(items.count, 2)
    }

    func testRootWildcard() throws {
        let array = JSONPathValue.array([.number(1), .number(2), .number(3)])
        XCTAssertEqual(try JSONPath.values(at: "$[*]", in: array), array.arrayValue)
        XCTAssertEqual(try JSONPath.values(at: "[*]", in: array), array.arrayValue)

        let object = JSONPathValue.object(["b": .number(2), "a": .number(1)])
        XCTAssertEqual(try JSONPath.values(at: "$.*", in: object), [.number(1), .number(2)])
    }

    func testRecursiveDescentFindsNestedKeys() throws {
        let value = root()
        XCTAssertEqual(try JSONPath.values(at: "$..name", in: value), [.string("first"), .string("second")])
        XCTAssertEqual(try JSONPath.values(at: "$..token", in: value), [.string("abc-123")])
        let all = try JSONPath.values(at: "$..*", in: value)
        // 顶层 6 个键 + data 下 4 个键 + 两个 item 对象（每个 2 个字段）的展开
        XCTAssertGreaterThan(all.count, 10)
        XCTAssertTrue(all.contains(.string("first")))
        XCTAssertTrue(all.contains(.object(["id": .number(1), "name": .string("first")])))
    }

    func testMissingKeyReturnsEmptyAndFirstValueNil() throws {
        let value = root()
        XCTAssertTrue(try JSONPath.values(at: "$.data.missing.deep", in: value).isEmpty)
        XCTAssertNil(JSONPath.firstValue(at: "$.data.missing", in: value))
        XCTAssertEqual(JSONPath.firstValue(at: "$.code", in: value), .number(200))
    }

    // MARK: - 语法错误

    func testInvalidPathsThrowDescriptiveErrors() {
        let invalidPaths = [
            "",
            "   ",
            "$.data[",
            "$['a-b'",
            "$[?(@.id > 1)]",
            "$..",
            "$.data.items[0:2]",
            "$.data.items[0,1]",
            "$[ ]",
            "$.data ..",
            "$.a]b"
        ]
        for path in invalidPaths {
            XCTAssertThrowsError(try JSONPath.values(at: path, in: root()), "路径应报错：\(path)") { error in
                guard let jsonPathError = error as? JSONPathError else {
                    XCTFail("应抛 JSONPathError：\(path)")
                    return
                }
                XCTAssertFalse(jsonPathError.message.isEmpty, "错误说明不应为空：\(path)")
            }
        }
    }

    func testValidationErrorHelper() {
        XCTAssertNil(JSONPath.validationError(for: "$.data.items[0].name"))
        XCTAssertNotNil(JSONPath.validationError(for: "$.data["))
        XCTAssertNotNil(JSONPath.validationError(for: ""))
    }

    // MARK: - JSON 值模型

    func testParseJSONScalarsAndContainers() {
        XCTAssertEqual(JSONPathValue.parse("null"), .null)
        XCTAssertEqual(JSONPathValue.parse("true"), .bool(true))
        XCTAssertEqual(JSONPathValue.parse("false"), .bool(false))
        XCTAssertEqual(JSONPathValue.parse("12.5"), .number(12.5))
        XCTAssertEqual(JSONPathValue.parse("\"hi\""), .string("hi"))
        XCTAssertEqual(JSONPathValue.parse("[1, \"a\"]"), .array([.number(1), .string("a")]))
        XCTAssertEqual(JSONPathValue.parse("{\"k\": 1}"), .object(["k": .number(1)]))
        XCTAssertNil(JSONPathValue.parse("{not json"))
        XCTAssertNil(JSONPathValue.parse(""))
    }

    func testDisplayStringAndJSONText() {
        XCTAssertEqual(JSONPathValue.string("abc").displayString, "abc")
        XCTAssertEqual(JSONPathValue.number(200).displayString, "200")
        XCTAssertEqual(JSONPathValue.number(200).jsonText, "200")
        XCTAssertEqual(JSONPathValue.number(1.5).displayString, "1.5")
        XCTAssertEqual(JSONPathValue.bool(true).displayString, "true")
        XCTAssertEqual(JSONPathValue.null.displayString, "null")
        XCTAssertEqual(
            JSONPathValue.object(["b": .number(2), "a": .string("x")]).jsonText,
            "{\"a\":\"x\",\"b\":2}"
        )
        XCTAssertEqual(
            JSONPathValue.array([.string("a\"b"), .string("line\nbreak")]).jsonText,
            "[\"a\\\"b\",\"line\\nbreak\"]"
        )
        XCTAssertEqual(JSONPathValue.string("abc").stringValue, "abc")
        XCTAssertNil(JSONPathValue.array([]).stringValue)
        XCTAssertNil(JSONPathValue.null.stringValue)
        XCTAssertFalse(JSONPathValue.object([:]).isScalar)
        XCTAssertTrue(JSONPathValue.number(1).isScalar)
    }

    func testMatchesStrictAndStringCoercion() {
        XCTAssertTrue(JSONPathValue.number(200).matches(.number(200)))
        XCTAssertFalse(JSONPathValue.number(200).matches(.number(201)))
        XCTAssertTrue(JSONPathValue.string("ok").matches(.string("ok")))
        // 数字 ↔ 字符串兜底
        XCTAssertTrue(JSONPathValue.number(200).matches(.string("200")))
        XCTAssertTrue(JSONPathValue.string("200").matches(.number(200)))
        XCTAssertTrue(JSONPathValue.bool(true).matches(.string("true")))
        XCTAssertFalse(JSONPathValue.string("200").matches(.number(201)))
        // 容器只和同类型比较
        XCTAssertFalse(JSONPathValue.array([.number(1)]).matches(.string("[1]")))
        XCTAssertTrue(
            JSONPathValue.object(["a": .array([.number(1), .bool(true)])])
                .matches(.object(["a": .array([.number(1), .bool(true)])]))
        )
        XCTAssertFalse(
            JSONPathValue.object(["a": .number(1), "b": .number(2)])
                .matches(.object(["a": .number(1)]))
        )
        XCTAssertFalse(JSONPathValue.string("x").matches(.null))
    }

    func testValuesInJSONTextThrowsOnInvalidJSON() throws {
        XCTAssertEqual(try JSONPath.values(at: "$.code", inJSONText: sampleJSON), [.number(200)])
        XCTAssertThrowsError(try JSONPath.values(at: "$.code", inJSONText: "<html>")) { error in
            XCTAssertEqual((error as? JSONPathError)?.message, "响应体不是合法 JSON")
        }
    }
}

private extension JSONPathValue {
    var arrayValue: [JSONPathValue] {
        if case .array(let items) = self { return items }
        return []
    }
}
