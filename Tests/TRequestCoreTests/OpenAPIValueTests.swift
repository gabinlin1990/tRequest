import XCTest
@testable import TRequestCore

/// `OpenAPIValue` / `OpenAPIJSON`：JSON 文本与数据树互转、转义、数字字面量保护。
final class OpenAPIValueTests: XCTestCase {

    func testJSONParseDecodesKeysStringsAndNumbers() {
        let json = #"{"a": 1, "b": -2.5e3, "c": "line\nquote\"slash\u4e2d\u6587", "d": [true, false, null], "e": {"nested key": "值"}}"#
        let parsed = OpenAPIJSON.parse(json)
        XCTAssertNil(parsed.error)
        let value = parsed.value
        XCTAssertEqual(value?.member("a"), .number("1"))
        XCTAssertEqual(value?.member("b"), .number("-2.5e3"))
        XCTAssertEqual(value?.string("c"), "line\nquote\"slash中文")
        XCTAssertEqual(value?.member("d"), .array([.bool(true), .bool(false), .null]))
        XCTAssertEqual(value?.member("e")?.string("nested key"), "值")
    }

    func testJSONParseSurrogatePairAndEscapedKeys() {
        let json = #"{"emoji": "\uD83D\uDE00", "k\"ey": 1}"#
        let parsed = OpenAPIJSON.parse(json)
        XCTAssertNil(parsed.error)
        XCTAssertEqual(parsed.value?.string("emoji"), "😀")
        XCTAssertEqual(parsed.value?.member("k\"ey"), .number("1"))
    }

    func testJSONParseFailureCarriesPosition() {
        let parsed = OpenAPIJSON.parse("{\n  \"a\": \n}")
        XCTAssertNil(parsed.value)
        XCTAssertTrue(parsed.error?.contains("第 3 行") == true, "\(parsed.error ?? "")")
    }

    func testJSONWriterRoundTripsAndEscapesControlCharacters() {
        let value = OpenAPIValue.object([
            OpenAPIObjectMember(key: "text", value: .string("a\"b\\c\nd\te\u{08}f\u{01}g")),
            OpenAPIObjectMember(key: "中文键", value: .string("值")),
            OpenAPIObjectMember(key: "n", value: .number("-0.5")),
            OpenAPIObjectMember(key: "b", value: .bool(true)),
            OpenAPIObjectMember(key: "nil", value: .null),
            OpenAPIObjectMember(key: "empty", value: .object([])),
            OpenAPIObjectMember(key: "list", value: .array([.number("1"), .string("x")]))
        ])
        let text = value.jsonString(pretty: true)
        let reparsed = OpenAPIJSON.parse(text)
        XCTAssertNil(reparsed.error, "写出的 JSON 必须合法：\(text)")
        XCTAssertEqual(reparsed.value, value)
        XCTAssertTrue(text.contains(#"\u0001"#))
        XCTAssertTrue(text.contains("中文键"))

        let compact = value.jsonString(pretty: false)
        XCTAssertFalse(compact.contains("\n"))
        XCTAssertEqual(OpenAPIJSON.parse(compact).value, value)
    }

    func testInvalidNumberLiteralIsWrittenAsJSONStringNotBrokenJSON() {
        let value = OpenAPIValue.object([OpenAPIObjectMember(key: "bad", value: .number("0x10"))])
        let text = value.jsonString(pretty: false)
        XCTAssertEqual(text, #"{"bad":"0x10"}"#)
        XCTAssertNotNil(OpenAPIJSON.parse(text).value)
    }

    func testExampleTextFormatting() {
        XCTAssertEqual(OpenAPIValue.string("hello").exampleText, "hello")
        XCTAssertEqual(OpenAPIValue.number("12").exampleText, "12")
        XCTAssertEqual(OpenAPIValue.bool(true).exampleText, "true")
        XCTAssertNil(OpenAPIValue.null.exampleText)
        XCTAssertEqual(OpenAPIValue.array([.number("1"), .string("a")]).exampleText, #"[1,"a"]"#)
        XCTAssertEqual(OpenAPIValue.object([OpenAPIObjectMember(key: "k", value: .string("v"))]).exampleText, #"{"k":"v"}"#)
    }
}
