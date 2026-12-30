import XCTest
@testable import TRequestCore

final class BodyEncoderTests: XCTestCase {

    private var temporaryFiles: [URL] = []

    override func tearDown() {
        for url in temporaryFiles {
            try? FileManager.default.removeItem(at: url)
        }
        temporaryFiles = []
        super.tearDown()
    }

    private func makeTemporaryFile(name: String, contents: Data) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-body-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try contents.write(to: url)
        temporaryFiles.append(dir)
        return url
    }

    // MARK: - none / raw / binary

    func testNoneEncodesToNil() throws {
        XCTAssertNil(try BodyEncoder.encode(.none, resolver: VariableResolver()))
    }

    func testRawJSONInterpolatesAndKeepsContentType() throws {
        let resolver = VariableResolver(context: ["id": "7"])
        let encoded = try XCTUnwrap(BodyEncoder.encode(.rawJSON("{\"id\": {{id}}}"), resolver: resolver))
        XCTAssertEqual(encoded.contentType, "application/json")
        XCTAssertEqual(String(data: encoded.data, encoding: .utf8), "{\"id\": 7}")
    }

    func testRawTextAndXMLContentTypes() throws {
        let resolver = VariableResolver()
        XCTAssertEqual(try BodyEncoder.encode(.rawXML("<a/>"), resolver: resolver)?.contentType, "application/xml")
        XCTAssertEqual(try BodyEncoder.encode(.rawText("hi"), resolver: resolver)?.contentType, "text/plain")
        // contentType 为空时不产生 Content-Type。
        XCTAssertNil(try BodyEncoder.encode(.raw(text: "hi", contentType: "  "), resolver: resolver)?.contentType)
    }

    func testBinaryDecodesBase64() throws {
        let payload = Data([0x00, 0x01, 0xFF, 0x7F])
        let encoded = try XCTUnwrap(BodyEncoder.encode(.binary(base64: payload.base64EncodedString()), resolver: VariableResolver()))
        XCTAssertEqual(encoded.data, payload)
        XCTAssertEqual(encoded.contentType, "application/octet-stream")
    }

    func testBinaryRejectsGarbageBase64() {
        // 只有非法字符时 Data(base64Encoded:) 会失败。
        XCTAssertThrowsError(try BodyEncoder.encode(.binary(base64: "!!!!not-base64!!!!"), resolver: VariableResolver()))
    }

    // MARK: - form-urlencoded

    func testFormURLEncodedPercentEncoding() throws {
        let items = [
            KeyValueItem(key: "name", value: "张 三"),
            KeyValueItem(key: "a&b", value: "c=d"),
            KeyValueItem(key: "skip", value: "nope", enabled: false),
            KeyValueItem(key: "", value: "emptykey"),
            KeyValueItem(key: "space", value: "hello world/x")
        ]
        let string = BodyEncoder.formURLEncodedString(items: items)
        XCTAssertEqual(string, "name=%E5%BC%A0%20%E4%B8%89&a%26b=c%3Dd&space=hello%20world%2Fx")

        let encoded = try XCTUnwrap(BodyEncoder.encode(.formUrlEncoded(items), resolver: VariableResolver()))
        XCTAssertEqual(encoded.contentType, "application/x-www-form-urlencoded; charset=utf-8")
        XCTAssertEqual(String(data: encoded.data, encoding: .utf8), string)
    }

    func testFormURLEncodedSkipsResolvedEmptyKey() {
        let resolver = VariableResolver(context: ["empty": "", "name": "v"])
        let items = [
            KeyValueItem(key: "{{empty}}", value: "ghost"),
            KeyValueItem(key: "  {{empty}}  ", value: "ghost2"),
            KeyValueItem(key: "a", value: "{{name}}")
        ]
        XCTAssertEqual(BodyEncoder.formURLEncodedString(items: items, resolver: resolver), "a=v", "解析后 key 为空的表单项不发 `=value`")
    }

    func testFormURLEncodedInterpolatesVariables() {
        let resolver = VariableResolver(context: ["user": "张三", "pass": "p&w"])
        let items = [KeyValueItem(key: "u", value: "{{user}}"), KeyValueItem(key: "p", value: "{{pass}}")]
        XCTAssertEqual(BodyEncoder.formURLEncodedString(items: items, resolver: resolver), "u=%E5%BC%A0%E4%B8%89&p=p%26w")
    }

    // MARK: - multipart

    func testMultipartTextPartsHaveBoundaryAndDisposition() throws {
        let parts: [MultipartPart] = [
            .text(name: "field", value: "value"),
            .text(name: "quoted\"name", value: "多行\n值")
        ]
        let boundary = "BOUNDARY-TEST"
        let data = try BodyEncoder.multipartData(parts: parts, boundary: boundary)
        let text = String(decoding: data, as: UTF8.self)

        XCTAssertTrue(text.hasPrefix("--BOUNDARY-TEST\r\n"), "应以第一条 boundary 开头")
        XCTAssertTrue(text.hasSuffix("--BOUNDARY-TEST--\r\n"), "应以结束 boundary 结尾")
        XCTAssertTrue(text.contains("Content-Disposition: form-data; name=\"field\"\r\n\r\nvalue\r\n"))
        XCTAssertTrue(text.contains("Content-Disposition: form-data; name=\"quoted\\\"name\""), "引号应被转义")
        XCTAssertTrue(text.contains("多行\n值"))
    }

    func testMultipartFilePartReadsFromDisk() throws {
        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])
        let fileURL = try makeTemporaryFile(name: "logo.png", contents: payload)

        let encoded = try XCTUnwrap(BodyEncoder.encode(
            .multipart([.file(name: "file", path: fileURL.path, contentType: nil)]),
            resolver: VariableResolver()
        ))

        let contentType = try XCTUnwrap(encoded.contentType)
        XCTAssertTrue(contentType.hasPrefix("multipart/form-data; boundary="))
        let boundary = String(contentType.dropFirst("multipart/form-data; boundary=".count))

        var expected = Data()
        expected.append(Data("--\(boundary)\r\n".utf8))
        expected.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"logo.png\"\r\n".utf8))
        expected.append(Data("Content-Type: image/png\r\n\r\n".utf8))
        expected.append(payload)
        expected.append(Data("\r\n--\(boundary)--\r\n".utf8))

        XCTAssertEqual(encoded.data, expected)
    }

    func testMultipartExplicitContentTypeWins() throws {
        let fileURL = try makeTemporaryFile(name: "data.bin", contents: Data("abc".utf8))
        let encoded = try XCTUnwrap(BodyEncoder.encode(
            .multipart([.file(name: "f", path: fileURL.path, contentType: "application/custom")]),
            resolver: VariableResolver()
        ))
        XCTAssertTrue(String(decoding: encoded.data, as: UTF8.self).contains("Content-Type: application/custom\r\n"))
    }

    func testMultipartInterpolatesPathsAndValues() throws {
        let fileURL = try makeTemporaryFile(name: "note.txt", contents: Data("hello".utf8))
        let resolver = VariableResolver(context: ["dir": fileURL.deletingLastPathComponent().path, "val": "V"])
        let data = try BodyEncoder.multipartData(
            parts: [
                .text(name: "f", value: "{{val}}"),
                .file(name: "up", path: "{{dir}}/note.txt", contentType: "text/plain")
            ],
            boundary: "B",
            resolver: resolver
        )
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\r\n\r\nV\r\n"))
        XCTAssertTrue(text.contains("filename=\"note.txt\""))
        XCTAssertTrue(text.contains("\r\n\r\nhello\r\n"))
    }

    func testMultipartMissingFileThrows() {
        XCTAssertThrowsError(try BodyEncoder.multipartData(
            parts: [.file(name: "f", path: "/tmp/definitely-not-here-\(UUID().uuidString).bin", contentType: nil)],
            boundary: "B"
        )) { error in
            guard case BodyEncoderError.fileNotFound = error else {
                return XCTFail("应为 fileNotFound，实际 \(error)")
            }
        }
    }

    func testBoundariesAreUnique() {
        let first = BodyEncoder.makeBoundary()
        let second = BodyEncoder.makeBoundary()
        XCTAssertTrue(first.hasPrefix("----tRequestBoundary"))
        XCTAssertNotEqual(first, second)
    }
}
