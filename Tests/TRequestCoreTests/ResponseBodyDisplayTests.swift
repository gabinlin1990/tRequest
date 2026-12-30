import XCTest
@testable import TRequestCore

/// `ResponseBodyDisplay`：响应体分类（只看 Content-Type + 前缀魔数/控制字节，不解码整段、不解析 JSON）、
/// `ResponseTextSlice`（按需读文本前缀 + UTF-8 边界截断），以及 `HTTPResponse` 的大小写不敏感响应头取值。
final class ResponseBodyDisplayTests: XCTestCase {

    private func classify(_ body: String, contentType: String?, byteCount: Int? = nil) -> ResponseBodyDisplay {
        ResponseBodyDisplay.classify(contentType: contentType, prefix: Data(body.utf8), byteCount: byteCount)
    }

    private func slice(_ body: String, limit: Int = ResponseBodyDisplay.defaultCharacterLimit) throws -> ResponseTextSlice {
        let responseBody = try ResponseBody(data: Data(body.utf8))
        return ResponseTextSlice.read(from: responseBody, characterLimit: limit)
    }

    // MARK: - JSON 识别（纯分类，不校验、不格式化）

    func testJSONByContentTypeIsClassifiedJSON() {
        let body = #"{"b":1,"a":[1,2],"c":{"d":"x"}}"#
        let display = classify(body, contentType: "application/json; charset=utf-8")
        XCTAssertEqual(display.kind, .json)
        XCTAssertTrue(display.isJSON)
        XCTAssertFalse(display.isBinary)
        XCTAssertEqual(display.label, "JSON")
        XCTAssertEqual(display.contentType, "application/json; charset=utf-8")
    }

    func testJSONByContentSniffingWhenContentTypeIsPlainText() {
        let display = classify(#"  {"ok": true, "n": 1.0}  "#, contentType: "text/plain")
        XCTAssertEqual(display.kind, .json)
        XCTAssertTrue(display.isJSON)
        XCTAssertEqual(display.label, "JSON")

        let array = classify("[1,2,3]", contentType: nil)
        XCTAssertEqual(array.kind, .json)

        // HTML / XML 声明里以 `{` 开头的文本不按 JSON 猜
        let html = classify("{not json}", contentType: "text/html")
        XCTAssertEqual(html.kind, .html)
    }

    func testDeclaredJSONWithInvalidBodyStillClassifiedJSONWithoutParsing() {
        let display = classify("{ not json", contentType: "application/json")
        XCTAssertEqual(display.kind, .json)
        XCTAssertTrue(display.isJSON, "分类只看 Content-Type，不做 validateJSON")
    }

    func testJSONWithWrongCaseContentTypeStillDetected() {
        let display = classify(#"{"a":1}"#, contentType: "Application/Problem+JSON")
        XCTAssertEqual(display.kind, .json)
        XCTAssertTrue(display.isJSON)
    }

    // MARK: - 其他文本类型

    func testHTMLAndXMLClassification() {
        let html = classify("<html><body>hi</body></html>", contentType: "text/html; charset=UTF-8")
        XCTAssertEqual(html.kind, .html)
        XCTAssertEqual(html.label, "HTML")
        XCTAssertFalse(html.isJSON)

        let xml = classify("<root><a/></root>", contentType: "application/xml")
        XCTAssertEqual(xml.kind, .xml)
        XCTAssertEqual(xml.label, "XML")
        XCTAssertFalse(xml.isJSON)
    }

    func testPlainTextAndMarkdownAreText() {
        let plain = classify("hello world", contentType: "text/plain")
        XCTAssertEqual(plain.kind, .text)
        XCTAssertEqual(plain.label, "Text")
        XCTAssertFalse(plain.isJSON)

        let noType = classify("just text", contentType: nil)
        XCTAssertEqual(noType.kind, .text)
    }

    func testEmptyAndWhitespaceOnlyBodiesAreTextNotJSON() {
        let empty = classify("", contentType: "application/json", byteCount: 0)
        XCTAssertEqual(empty.kind, .text)
        XCTAssertFalse(empty.isJSON)

        let blank = classify("  \n ", contentType: "application/json")
        XCTAssertEqual(blank.kind, .text)
        XCTAssertFalse(blank.isJSON)
    }

    // MARK: - 图片

    private static let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0xFF, 0xFE])

    private func classifyBytes(_ data: Data, contentType: String?) -> ResponseBodyDisplay {
        ResponseBodyDisplay.classify(contentType: contentType, prefix: data)
    }

    func testPNGContentTypeIsClassifiedImageWithNoText() {
        let display = classifyBytes(Self.pngBytes, contentType: "image/png")
        XCTAssertEqual(display.kind, .image)
        XCTAssertTrue(display.isImage)
        XCTAssertTrue(display.isImagePreviewable)
        XCTAssertFalse(display.isBinary)
        XCTAssertFalse(display.isJSON)
        XCTAssertEqual(display.label, "图片（image/png）")
        XCTAssertEqual(display.imageFormat, .png)
        XCTAssertEqual(display.imageMIMEType, "image/png")
        XCTAssertEqual(display.contentType, "image/png")
    }

    func testImageContentTypeWithParametersAndUppercaseStillImage() {
        let withParam = classifyBytes(Self.pngBytes, contentType: "image/png; charset=binary")
        XCTAssertEqual(withParam.kind, .image)
        XCTAssertEqual(withParam.imageFormat, .png)
        XCTAssertEqual(withParam.label, "图片（image/png）", "标签用去掉参数、小写后的 essence")
        XCTAssertEqual(withParam.contentType, "image/png; charset=binary", "原始 Content-Type 保留")

        let upper = classifyBytes(Data([0xFF, 0xD8, 0xFF, 0xE0]), contentType: "  IMAGE/JPEG  ")
        XCTAssertEqual(upper.kind, .image)
        XCTAssertEqual(upper.imageFormat, .jpeg)
        XCTAssertEqual(upper.label, "图片（image/jpeg）")
        XCTAssertEqual(upper.imageFormat?.fileExtension, "jpg")
    }

    func testImageClassificationEvenWhenBodyIsDecodableUTF8() {
        // 声明是图片时，即使字节碰巧是合法 UTF-8 也归图片
        let display = classifyBytes(Data("GIF89a".utf8), contentType: "image/gif")
        XCTAssertEqual(display.kind, .image)
        XCTAssertEqual(display.imageFormat, .gif)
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
            let display = classifyBytes(Data([0x00]), contentType: contentType)
            XCTAssertEqual(display.kind, .image, contentType)
            XCTAssertEqual(display.imageFormat, format, contentType)
            XCTAssertTrue(display.isImagePreviewable, contentType)
            XCTAssertEqual(display.imageFormat?.fileExtension, ext, contentType)
            XCTAssertEqual(display.imageFormat?.mimeType, mime, contentType)
            XCTAssertEqual(display.label, "图片（\(contentType)）", contentType)
        }
    }

    func testUnknownImageSubtypeIsImageButNotPreviewable() {
        let display = classifyBytes(Data([0x01, 0x02, 0x03]), contentType: "image/x-foo")
        XCTAssertEqual(display.kind, .image, "未知 image/* 仍归 image，App 回退「无法解码 / 无法预览」")
        XCTAssertTrue(display.isImage)
        XCTAssertFalse(display.isImagePreviewable)
        XCTAssertNil(display.imageFormat)
        XCTAssertEqual(display.label, "图片（image/x-foo）")
        XCTAssertEqual(display.imageMIMEType, "image/x-foo")
    }

    func testSVGIsNotImagePreviewAndStaysXML() {
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\"><rect/></svg>"
        let display = classify(svg, contentType: "image/svg+xml")
        XCTAssertNotEqual(display.kind, .image, "SVG 不做图片预览，按 XML 文本处理")
        XCTAssertEqual(display.kind, .xml)
        XCTAssertFalse(display.isImagePreviewable)
        XCTAssertNil(display.imageFormat)
        XCTAssertEqual(display.label, "XML")
    }

    func testMagicNumberSniffingWhenContentTypeIsNotImage() {
        let png = classifyBytes(Self.pngBytes, contentType: "application/octet-stream")
        XCTAssertEqual(png.kind, .image)
        XCTAssertEqual(png.imageFormat, .png)
        XCTAssertTrue(png.isImagePreviewable)
        XCTAssertEqual(png.label, "图片（image/png）")
        XCTAssertEqual(png.contentType, "application/octet-stream")

        let jpeg = classifyBytes(Data([0xFF, 0xD8, 0xFF, 0xE1, 0x00, 0x10]), contentType: nil)
        XCTAssertEqual(jpeg.kind, .image)
        XCTAssertEqual(jpeg.imageFormat, .jpeg)

        let gif = classifyBytes(Data([0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00]), contentType: "application/octet-stream")
        XCTAssertEqual(gif.kind, .image)
        XCTAssertEqual(gif.imageFormat, .gif)

        let webp = classifyBytes(Data([0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38]), contentType: nil)
        XCTAssertEqual(webp.kind, .image)
        XCTAssertEqual(webp.imageFormat, .webp)
        XCTAssertEqual(webp.label, "图片（image/webp）")
    }

    func testTruncatedOrShortMagicBytesDoNotCountAsImage() {
        let partialPNG = classifyBytes(Data([0x89, 0x50, 0x4E, 0x47, 0xFF, 0xFE]), contentType: "application/octet-stream")
        XCTAssertEqual(partialPNG.kind, .binary)
        XCTAssertNil(partialPNG.imageFormat)

        let riff = classifyBytes(Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00, 0x57, 0x41, 0x56, 0x45, 0xFF]), contentType: "application/octet-stream")
        XCTAssertEqual(riff.kind, .binary)
        XCTAssertNil(riff.imageFormat)
    }

    // MARK: - 二进制

    func testInvalidUTF8BytesAreBinary() {
        let bytes = Data([0x48, 0x69, 0xFF, 0xFE, 0x21]) // Hi + 非法 UTF-8 序列 + !
        let display = classifyBytes(bytes, contentType: "text/plain")
        XCTAssertEqual(display.kind, .binary)
    }

    func testEmbeddedNULByteIsBinaryEvenIfContentTypeSaysText() {
        let display = classifyBytes(Data([0x41, 0x00, 0x42]), contentType: "text/plain")
        XCTAssertEqual(display.kind, .binary)
    }

    func testPrefixEndingMidUTF8CharacterIsNotBinary() {
        // 前缀切在 emoji 中间（4 字节字符只留前 2 字节）不应把文本误判成二进制
        let cut = Data(Array("😀".utf8).prefix(2))
        XCTAssertEqual(classifyBytes(cut, contentType: "text/plain").kind, .text, "切在多字节字符中间的前缀仍是文本")

        // 正常文本 + 末尾半个 emoji：去掉不完整尾部后照常解码
        let withTail = Data("hello".utf8) + Data(Array("😀".utf8).prefix(2))
        XCTAssertEqual(ResponseBodyDisplay.decodeUTF8Prefix(withTail), "hello")
    }

    // MARK: - 文本片段（按需读取 / 截断）

    func testTextSliceReadsAndDecodesText() throws {
        let text = try slice("hello 世界")
        XCTAssertEqual(text.text, "hello 世界")
        XCTAssertFalse(text.isTruncated)
        XCTAssertEqual(text.totalByteCount, Data("hello 世界".utf8).count)
    }

    func testLongBodyTruncatesDisplayText() throws {
        let json = #"{"a":""# + String(repeating: "x", count: 500) + #""}"#
        let text = try slice(json, limit: 100)
        XCTAssertTrue(text.isTruncated)
        XCTAssertEqual(text.text.count, 100)
        XCTAssertEqual(text.totalByteCount, Data(json.utf8).count)
    }

    func testExactlyAtLimitIsNotTruncated() throws {
        let body = String(repeating: "a", count: 50)
        let exact = try slice(body, limit: 50)
        XCTAssertFalse(exact.isTruncated)
        XCTAssertEqual(exact.text.count, 50)

        let over = try slice(String(repeating: "a", count: 51), limit: 50)
        XCTAssertTrue(over.isTruncated)
        XCTAssertEqual(over.text.count, 50)
    }

    func testDefaultCharacterLimitIs200k() {
        XCTAssertEqual(ResponseBodyDisplay.defaultCharacterLimit, 200_000)
        XCTAssertEqual(ResponseBodyDisplay.sniffByteLimit, 4096)
    }

    func testCharacterCountUsesGraphemeClustersForTruncation() throws {
        let body = "😀😀😀😀😀"
        let text = try slice(body, limit: 3)
        XCTAssertTrue(text.isTruncated)
        XCTAssertEqual(text.text, "😀😀😀")
        XCTAssertEqual(text.totalByteCount, Data(body.utf8).count)

        let mixed = try slice("a😀😀", limit: 2)
        XCTAssertEqual(mixed.text, "a😀")
        let whole = try slice("a😀😀", limit: 10)
        XCTAssertEqual(whole.text, "a😀😀")
        XCTAssertFalse(whole.isTruncated)
    }

    func testTextSliceTruncationNeverSplitsUTF8Characters() throws {
        // 400 个中文字符（3 字节）/ emoji（4 字节），上限切在字节边界中间也不出乱码
        let chinese = String(repeating: "中", count: 400)
        let text = try slice(chinese, limit: 101)
        XCTAssertEqual(text.text.count, 101)
        XCTAssertTrue(text.text.allSatisfy { $0 == "中" })
        XCTAssertTrue(text.isTruncated)

        let emoji = String(repeating: "😀", count: 300)
        let emojiSlice = try slice(emoji, limit: 201)
        XCTAssertEqual(emojiSlice.text.count, 201)
        XCTAssertFalse(emojiSlice.text.contains("\u{FFFD}"))
        XCTAssertTrue(emojiSlice.isTruncated)
    }

    func testHugeTextOnlyReadsByteBudgetPrefixNotWholeFile() throws {
        // 5 MB ASCII：分类只读 4 KB；文本片段只读 limit × 4 = 4000 字节
        let body = try ResponseBody(data: Data(String(repeating: "a", count: 5 * 1024 * 1024).utf8))
        let display = ResponseBodyDisplay.classify(contentType: "text/plain", body: body)
        XCTAssertEqual(display.kind, .text)
        XCTAssertLessThanOrEqual(body.totalBytesRead, ResponseBodyDisplay.sniffByteLimit, "分类只读前 4 KB")

        let before = body.totalBytesRead
        let text = ResponseTextSlice.read(from: body, characterLimit: 1000)
        XCTAssertEqual(text.text.count, 1000)
        XCTAssertTrue(text.isTruncated)
        XCTAssertEqual(text.totalByteCount, 5 * 1024 * 1024)
        XCTAssertEqual(body.totalBytesRead - before, 4000, "limit=1000 → 最多读 limit×4 字节，不读全文")
    }

    func testExpandsReadWindowForMultibyteText() throws {
        // 1500 个 4 字节 emoji，limit 1000：初始 4000 字节只够 1000 字符（恰好够）→ 截断
        let emoji = String(repeating: "😀", count: 1500)
        let body = try ResponseBody(data: Data(emoji.utf8))
        let text = ResponseTextSlice.read(from: body, characterLimit: 1000)
        XCTAssertEqual(text.text.count, 1000)
        XCTAssertTrue(text.isTruncated)
        XCTAssertLessThan(body.totalBytesRead, Data(emoji.utf8).count, "只读了需要的窗口而不是整份")

        // limit 比字符数大：读完整个文件但不截断
        let small = try ResponseBody(data: Data(String(repeating: "😀", count: 10).utf8))
        let whole = ResponseTextSlice.read(from: small, characterLimit: 100)
        XCTAssertEqual(whole.text.count, 10)
        XCTAssertFalse(whole.isTruncated)
    }

    func testEmptyBodyTextSlice() throws {
        let body = try ResponseBody(data: Data())
        let text = ResponseTextSlice.read(from: body, characterLimit: 100)
        XCTAssertEqual(text.text, "")
        XCTAssertFalse(text.isTruncated)
        XCTAssertEqual(text.totalByteCount, 0)
        XCTAssertEqual(body.totalBytesRead, 0)
    }

    // MARK: - HTTPResponse 响应头查找

    private func makeResponse(headers: [String: String], body: String) throws -> HTTPResponse {
        HTTPResponse(
            statusCode: 200,
            headers: headers,
            body: try ResponseBody(data: Data(body.utf8)),
            durationMs: 1,
            finalURL: nil
        )
    }

    func testHTTPResponseContentTypeLookupIsCaseInsensitive() throws {
        let response = try makeResponse(headers: ["content-type": "application/json", "X-Test": "1"], body: "{}")
        XCTAssertEqual(response.contentType, "application/json")
        XCTAssertEqual(response.headerValue("x-test"), "1")
        XCTAssertEqual(response.headerValue("X-TEST"), "1")
        XCTAssertNil(response.headerValue("Missing"))
        XCTAssertEqual(response.bodyText(), "{}")
        XCTAssertEqual(try response.readBody(maxBytes: 1), Data("{".utf8))
        XCTAssertEqual(response.bodyFileURL, response.body.fileURL)

        let upper = try makeResponse(headers: ["Content-Type": "text/html"], body: "")
        XCTAssertEqual(upper.contentType, "text/html")
        XCTAssertEqual(upper.headerValue("content-type"), "text/html")
    }
}
