import XCTest
@testable import TRequestCore

/// `ResponseBodyDisplay`：响应体分类（JSON / HTML / XML / 文本 / 二进制）、截断、Pretty 文本，以及
/// `HTTPResponse` 的大小写不敏感响应头取值。
final class ResponseBodyDisplayTests: XCTestCase {

    private func make(_ body: String, contentType: String?, limit: Int = ResponseBodyDisplay.defaultCharacterLimit) -> ResponseBodyDisplay {
        ResponseBodyDisplay.make(contentType: contentType, body: Data(body.utf8), characterLimit: limit)
    }

    // MARK: - JSON 识别

    func testJSONByContentTypeIsPrettyFormattedAndOrdered() {
        let body = #"{"b":1,"a":[1,2],"c":{"d":"x"}}"#
        let display = make(body, contentType: "application/json; charset=utf-8")
        XCTAssertEqual(display.kind, .json)
        XCTAssertTrue(display.isJSON)
        XCTAssertFalse(display.isBinary)
        XCTAssertFalse(display.isTruncated)
        XCTAssertEqual(display.label, "JSON")
        XCTAssertEqual(display.contentType, "application/json; charset=utf-8")
        XCTAssertEqual(display.text, body)
        XCTAssertEqual(display.totalCharacterCount, body.count)
        XCTAssertEqual(display.prettyText, """
        {
          "b": 1,
          "a": [
            1,
            2
          ],
          "c": {
            "d": "x"
          }
        }
        """)
    }

    func testJSONByContentSniffingWhenContentTypeIsPlainText() {
        let display = make(#"  {"ok": true, "n": 1.0}  "#, contentType: "text/plain")
        XCTAssertEqual(display.kind, .json)
        XCTAssertTrue(display.isJSON)
        XCTAssertEqual(display.label, "JSON")
        XCTAssertNotNil(display.prettyText)
    }

    func testDeclaredJSONWithInvalidBodyStillJSONButNoPretty() {
        let display = make("{ not json", contentType: "application/json")
        XCTAssertEqual(display.kind, .json)
        XCTAssertTrue(display.isJSON)
        XCTAssertEqual(display.text, "{ not json")
        XCTAssertNil(display.prettyText, "非法 JSON 不给 Pretty 文本（界面按原文显示）")
    }

    func testJSONWithWrongCaseContentTypeStillDetected() {
        let display = make(#"{"a":1}"#, contentType: "Application/Problem+JSON")
        XCTAssertEqual(display.kind, .json)
        XCTAssertTrue(display.isJSON)
    }

    // MARK: - 其他文本类型

    func testHTMLAndXMLClassification() {
        let html = make("<html><body>hi</body></html>", contentType: "text/html; charset=UTF-8")
        XCTAssertEqual(html.kind, .html)
        XCTAssertEqual(html.label, "HTML")
        XCTAssertFalse(html.isJSON)
        XCTAssertNil(html.prettyText)

        let xml = make("<root><a/></root>", contentType: "application/xml")
        XCTAssertEqual(xml.kind, .xml)
        XCTAssertEqual(xml.label, "XML")
        XCTAssertFalse(xml.isJSON)
    }

    func testPlainTextAndMarkdownAreText() {
        let plain = make("hello world", contentType: "text/plain")
        XCTAssertEqual(plain.kind, .text)
        XCTAssertEqual(plain.label, "Text")
        XCTAssertFalse(plain.isJSON)
        XCTAssertEqual(plain.text, "hello world")

        let noType = make("just text", contentType: nil)
        XCTAssertEqual(noType.kind, .text)
        XCTAssertEqual(noType.text, "just text")
    }

    func testEmptyAndWhitespaceOnlyBodiesAreTextNotJSON() {
        let empty = make("", contentType: "application/json")
        XCTAssertEqual(empty.kind, .text)
        XCTAssertFalse(empty.isJSON)
        XCTAssertEqual(empty.text, "")
        XCTAssertEqual(empty.totalCharacterCount, 0)
        XCTAssertNil(empty.prettyText)

        let blank = make("  \n ", contentType: "application/json")
        XCTAssertEqual(blank.kind, .text)
        XCTAssertFalse(blank.isJSON)
        XCTAssertNil(blank.prettyText)
    }

    // MARK: - 二进制

    func testBinaryBodyWithPNGBytesIsClassifiedBinary() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0xFF, 0xFE])
        let display = ResponseBodyDisplay.make(contentType: "image/png", body: png)
        XCTAssertEqual(display.kind, .binary)
        XCTAssertTrue(display.isBinary)
        XCTAssertTrue(display.isJSON == false)
        XCTAssertEqual(display.label, "Binary")
        XCTAssertNil(display.text, "二进制不输出文本，界面显示占位文案")
        XCTAssertNil(display.prettyText)
        XCTAssertEqual(display.contentType, "image/png")
    }

    func testInvalidUTF8BytesAreBinary() {
        let bytes = Data([0x48, 0x69, 0xFF, 0xFE, 0x21]) // Hi + 非法 UTF-8 序列 + !
        let display = ResponseBodyDisplay.make(contentType: "text/plain", body: bytes)
        XCTAssertEqual(display.kind, .binary)
        XCTAssertNil(display.text)
    }

    func testEmbeddedNULByteIsBinaryEvenIfContentTypeSaysText() {
        let bytes = Data([0x41, 0x00, 0x42]) // A\0B
        let display = ResponseBodyDisplay.make(contentType: "text/plain", body: bytes)
        XCTAssertEqual(display.kind, .binary)
        XCTAssertNil(display.text)
    }

    // MARK: - 截断

    func testLongBodyTruncatesDisplayTextAndSkipsPretty() {
        let json = #"{"a":""# + String(repeating: "x", count: 500) + #""}"#
        let display = make(json, contentType: "application/json", limit: 100)
        XCTAssertTrue(display.isTruncated)
        XCTAssertEqual(display.text?.count, 100)
        XCTAssertEqual(display.totalCharacterCount, json.count)
        XCTAssertTrue(display.isJSON, "Content-Type 声明是 JSON，截断后仍然按 JSON 对待")
        XCTAssertNil(display.prettyText, "截断后的前缀不是合法 JSON，不格式化")
    }

    func testExactlyAtLimitIsNotTruncated() {
        let body = String(repeating: "a", count: 50)
        let display = make(body, contentType: "text/plain", limit: 50)
        XCTAssertFalse(display.isTruncated)
        XCTAssertEqual(display.text?.count, 50)

        let over = make(String(repeating: "a", count: 51), contentType: "text/plain", limit: 50)
        XCTAssertTrue(over.isTruncated)
        XCTAssertEqual(over.text?.count, 50)
    }

    func testDefaultCharacterLimitIs200k() {
        XCTAssertEqual(ResponseBodyDisplay.defaultCharacterLimit, 200_000)
    }

    func testCharacterCountUsesGraphemeClustersForTruncation() {
        // 中文 / emoji 按 Character 截断，不会把代理对劈开
        let body = "😀😀😀😀😀"
        let display = make(body, contentType: "text/plain", limit: 3)
        XCTAssertTrue(display.isTruncated)
        XCTAssertEqual(display.text, "😀😀😀")
        XCTAssertEqual(display.totalCharacterCount, 5)
    }

    // MARK: - HTTPResponse 响应头查找

    func testHTTPResponseContentTypeLookupIsCaseInsensitive() {
        let response = HTTPResponse(
            statusCode: 200,
            headers: ["content-type": "application/json", "X-Test": "1"],
            body: Data("{}".utf8),
            durationMs: 1,
            byteCount: 2,
            finalURL: nil
        )
        XCTAssertEqual(response.contentType, "application/json")
        XCTAssertEqual(response.headerValue("x-test"), "1")
        XCTAssertEqual(response.headerValue("X-TEST"), "1")
        XCTAssertNil(response.headerValue("Missing"))

        let upper = HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "text/html"],
            body: Data(),
            durationMs: 1,
            byteCount: 0,
            finalURL: nil
        )
        XCTAssertEqual(upper.contentType, "text/html")
        XCTAssertEqual(upper.headerValue("content-type"), "text/html")
    }
}
