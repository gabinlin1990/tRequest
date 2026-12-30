import XCTest
@testable import TRequestCore

/// `ResponseBodyDisplay`：响应体分类（JSON / HTML / XML / 文本 / 图片 / 二进制）、截断、Pretty 文本，以及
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

    // MARK: - 图片

    private static let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0xFF, 0xFE])

    func testPNGContentTypeIsClassifiedImageWithNoText() {
        let display = ResponseBodyDisplay.make(contentType: "image/png", body: Self.pngBytes)
        XCTAssertEqual(display.kind, .image)
        XCTAssertTrue(display.isImage)
        XCTAssertTrue(display.isImagePreviewable)
        XCTAssertFalse(display.isBinary)
        XCTAssertFalse(display.isJSON)
        XCTAssertEqual(display.label, "图片（image/png）")
        XCTAssertEqual(display.imageFormat, .png)
        XCTAssertEqual(display.imageMIMEType, "image/png")
        XCTAssertNil(display.text, "图片不输出文本，界面显示预览而不是乱码")
        XCTAssertNil(display.prettyText)
        XCTAssertEqual(display.totalCharacterCount, 0)
        XCTAssertFalse(display.isTruncated)
        XCTAssertEqual(display.contentType, "image/png")
    }

    func testImageContentTypeWithParametersAndUppercaseStillImage() {
        let withParam = ResponseBodyDisplay.make(contentType: "image/png; charset=binary", body: Self.pngBytes)
        XCTAssertEqual(withParam.kind, .image)
        XCTAssertEqual(withParam.imageFormat, .png)
        XCTAssertEqual(withParam.label, "图片（image/png）", "标签用去掉参数、小写后的 essence")
        XCTAssertEqual(withParam.contentType, "image/png; charset=binary", "原始 Content-Type 保留")

        let upper = ResponseBodyDisplay.make(contentType: "  IMAGE/JPEG  ", body: Data([0xFF, 0xD8, 0xFF, 0xE0]))
        XCTAssertEqual(upper.kind, .image)
        XCTAssertEqual(upper.imageFormat, .jpeg)
        XCTAssertEqual(upper.label, "图片（image/jpeg）")
        XCTAssertEqual(upper.imageFormat?.fileExtension, "jpg")
    }

    func testImageClassificationEvenWhenBodyIsDecodableUTF8() {
        // 声明是图片时，即使字节碰巧是合法 UTF-8 也归图片、不生成文本
        let display = ResponseBodyDisplay.make(contentType: "image/gif", body: Data("GIF89a".utf8))
        XCTAssertEqual(display.kind, .image)
        XCTAssertEqual(display.imageFormat, .gif)
        XCTAssertNil(display.text)
        XCTAssertEqual(display.totalCharacterCount, 0)
    }

    func testKnownRasterFormatsArePreviewable() {
        let cases: [(String, ResponseImageFormat, String, String)] = [
            ("image/png", .png, "png", "image/png"),
            ("image/jpeg", .jpeg, "jpg", "image/jpeg"),
            ("image/jpg", .jpeg, "jpg", "image/jpeg"),
            ("image/gif", .gif, "gif", "image/gif"),
            ("image/webp", .webp, "webp", "image/webp"),
            ("image/heic", .heic, "heic", "image/heic"),
            ("image/heif", .heif, "heif", "image/heif"),
            ("image/tiff", .tiff, "tiff", "image/tiff"),
            ("image/bmp", .bmp, "bmp", "image/bmp"),
            ("image/x-ms-bmp", .bmp, "bmp", "image/bmp"),
            ("image/x-icon", .ico, "ico", "image/ico"),
            ("image/vnd.microsoft.icon", .ico, "ico", "image/ico"),
        ]
        for (contentType, format, ext, mime) in cases {
            let display = ResponseBodyDisplay.make(contentType: contentType, body: Data([0x00]))
            XCTAssertEqual(display.kind, .image, contentType)
            XCTAssertEqual(display.imageFormat, format, contentType)
            XCTAssertTrue(display.isImagePreviewable, contentType)
            XCTAssertEqual(display.imageFormat?.fileExtension, ext, contentType)
            XCTAssertEqual(display.imageFormat?.mimeType, mime, contentType)
            XCTAssertEqual(display.label, "图片（\(contentType)）", contentType)
        }
    }

    func testUnknownImageSubtypeIsImageButNotPreviewable() {
        let display = ResponseBodyDisplay.make(contentType: "image/x-foo", body: Data([0x01, 0x02, 0x03]))
        XCTAssertEqual(display.kind, .image, "未知 image/* 仍归 image，App 回退「无法解码 / 无法预览」")
        XCTAssertTrue(display.isImage)
        XCTAssertFalse(display.isImagePreviewable)
        XCTAssertNil(display.imageFormat)
        XCTAssertNil(display.text)
        XCTAssertEqual(display.label, "图片（image/x-foo）")
        XCTAssertEqual(display.imageMIMEType, "image/x-foo")
    }

    func testSVGIsNotImagePreviewAndStaysXML() {
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect/></svg>"
        let display = make(svg, contentType: "image/svg+xml")
        XCTAssertNotEqual(display.kind, .image, "SVG 不做图片预览，按 XML 文本处理")
        XCTAssertEqual(display.kind, .xml)
        XCTAssertFalse(display.isImagePreviewable)
        XCTAssertNil(display.imageFormat)
        XCTAssertEqual(display.label, "XML")
        XCTAssertEqual(display.text, svg)
    }

    func testMagicNumberSniffingWhenContentTypeIsNotImage() {
        let png = ResponseBodyDisplay.make(contentType: "application/octet-stream", body: Self.pngBytes)
        XCTAssertEqual(png.kind, .image)
        XCTAssertEqual(png.imageFormat, .png)
        XCTAssertTrue(png.isImagePreviewable)
        XCTAssertEqual(png.label, "图片（image/png）")
        XCTAssertNil(png.text)
        XCTAssertEqual(png.contentType, "application/octet-stream")

        let jpeg = ResponseBodyDisplay.make(contentType: nil, body: Data([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x10]))
        XCTAssertEqual(jpeg.kind, .image)
        XCTAssertEqual(jpeg.imageFormat, .jpeg)
        XCTAssertEqual(jpeg.label, "图片（image/jpeg）")
        XCTAssertNil(jpeg.text, "按魔数识别成图片时也不生成乱码文本")

        let gif = ResponseBodyDisplay.make(contentType: "application/octet-stream", body: Data([0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00]))
        XCTAssertEqual(gif.kind, .image)
        XCTAssertEqual(gif.imageFormat, .gif)

        let webp = ResponseBodyDisplay.make(contentType: nil, body: Data([0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38]))
        XCTAssertEqual(webp.kind, .image)
        XCTAssertEqual(webp.imageFormat, .webp)
        XCTAssertEqual(webp.label, "图片（image/webp）")
    }

    func testTruncatedOrShortMagicBytesDoNotCountAsImage() {
        // 只有 PNG 前 4 个字节：不够魔数 → 仍是二进制
        let partialPNG = ResponseBodyDisplay.make(contentType: "application/octet-stream", body: Data([0x89, 0x50, 0x4E, 0x47, 0xFF, 0xFE]))
        XCTAssertEqual(partialPNG.kind, .binary)
        XCTAssertNil(partialPNG.imageFormat)

        // RIFF 但不是 WEBP → 不是图片
        let riff = ResponseBodyDisplay.make(contentType: "application/octet-stream", body: Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00, 0x57, 0x41, 0x56, 0x45, 0xFF]))
        XCTAssertEqual(riff.kind, .binary)
        XCTAssertNil(riff.imageFormat)
    }

    // MARK: - 二进制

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
