import XCTest
@testable import TRequestCore

/// 历史快照大 body 瘦身（`RequestHistorySlimming` / `RequestHistoryBodyInfo`）。
final class RequestHistorySlimmingTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-history-slim-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeEntry(request: APIRequest, responsePreview: String? = nil) -> RequestHistoryEntry {
        RequestHistoryEntry(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000),
            method: request.method,
            request: request,
            statusCode: 200,
            durationMs: 12,
            byteCount: 34,
            responsePreview: responsePreview,
            responseContentType: responsePreview == nil ? nil : "text/plain"
        )
    }

    // MARK: - 阈值与工具

    func testThresholdConstantsAndUTF8Prefix() {
        XCTAssertEqual(RequestHistorySlimming.bodyPreviewByteLimit, 4096)
        XCTAssertEqual(RequestHistorySlimming.structuredBodyByteLimit, 8192)
        XCTAssertEqual(RequestHistorySlimming.graphQLFieldByteLimit, 4096)
        XCTAssertEqual(RequestHistorySlimming.entryByteLimit, 64 * 1024)

        XCTAssertEqual(RequestHistorySlimming.utf8Prefix("hello", maxBytes: 10), "hello")
        XCTAssertEqual(RequestHistorySlimming.utf8Prefix("hello", maxBytes: 3), "hel")
        XCTAssertEqual(RequestHistorySlimming.utf8Prefix("hello", maxBytes: 0), "")
        // 多字节字符不被劈开：a(1) + 😀(4) = 5 字节
        XCTAssertEqual(RequestHistorySlimming.utf8Prefix("a😀😀", maxBytes: 5), "a😀")
        XCTAssertEqual(RequestHistorySlimming.utf8Prefix("a😀😀", maxBytes: 4), "a")
        XCTAssertEqual(RequestHistorySlimming.utf8Prefix("你好世界", maxBytes: 7), "你好", "3+3=6 ≤ 7，再加一个就 9")
        XCTAssertEqual(RequestHistorySlimming.utf8Prefix("你好世界", maxBytes: 6), "你好")
        XCTAssertEqual(RequestHistorySlimming.utf8Prefix("你好世界", maxBytes: 8), "你好")
    }

    // MARK: - raw 文本

    func testLargeRawBodyIsSlimmedOnWriteAndHistoryFileStaysSmall() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        let bigBody = String(repeating: "a", count: 70_000)
        let request = APIRequest(name: "大 body", method: .post, url: "https://api.test/big",
                                 body: .raw(text: bigBody, contentType: "text/plain"))
        let entry = makeEntry(request: request)

        XCTAssertTrue(entry.isRequestBodyTruncated)
        XCTAssertEqual(entry.request.body, .raw(text: String(repeating: "a", count: 4096), contentType: "text/plain"),
                       "只保留前 4 KB 预览")
        XCTAssertEqual(entry.requestBodyInfo?.truncated, true)
        XCTAssertEqual(entry.requestBodyInfo?.bodyByteCount, 70_000)
        XCTAssertEqual(entry.requestBodyInfo?.binaryStripped, false)
        XCTAssertEqual(entry.requestBodyInfo?.fieldsTrimmed, false)

        try store.append(entry)
        let fileSize = try Data(contentsOf: store.fileURL).count
        XCTAssertLessThan(fileSize, 32 * 1024, "70 KB 请求体写入后 history.json 应 < 32 KB（实际 \(fileSize) 字节）")
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains(String(repeating: "a", count: 5000)), "完整 70 KB 不应进历史文件")
        XCTAssertTrue(text.contains("requestBodyInfo"))
        XCTAssertTrue(text.contains("\"truncated\" : true"))
        XCTAssertTrue(text.contains("\"bodyByteCount\" : 70000"))

        let loaded = try XCTUnwrap(store.load().first)
        XCTAssertTrue(loaded.isRequestBodyTruncated)
        XCTAssertEqual(loaded.requestBodyInfo, entry.requestBodyInfo, "读回标记一致")
        XCTAssertEqual(loaded.request.body, entry.request.body, "读回预览一致")
        XCTAssertEqual(loaded.requestBodyInfo?.bodyByteCount, 70_000)
    }

    func testRawBodyPreviewContentAndUTF8Boundary() throws {
        let chinese = String(repeating: "你", count: 3000) // 9000 字节
        let request = APIRequest(name: "中文 body", method: .post, url: "https://api.test/cn",
                                 body: .raw(text: chinese, contentType: "text/plain"))
        let entry = makeEntry(request: request)
        guard case .raw(let preview, let contentType) = entry.request.body else {
            return XCTFail("应仍是 raw")
        }
        XCTAssertEqual(contentType, "text/plain")
        XCTAssertEqual(preview.utf8.count, 4095, "3 字节字符最多放 1365 个 = 4095 字节")
        XCTAssertEqual(preview, String(repeating: "你", count: 1365))
        XCTAssertEqual(entry.requestBodyInfo?.bodyByteCount, 9000)

        // 恰好 4096 字节的文本不截断（requestBodyInfo 为 nil）
        let exact = String(repeating: "a", count: 4096)
        let exactEntry = makeEntry(request: APIRequest(name: "刚好", method: .post, url: "https://api.test/exact",
                                                       body: .raw(text: exact, contentType: "text/plain")))
        XCTAssertNil(exactEntry.requestBodyInfo)
        XCTAssertFalse(exactEntry.isRequestBodyTruncated)
        XCTAssertEqual(exactEntry.request.body, .raw(text: exact, contentType: "text/plain"))
    }

    func testSmallBodyIsUnchangedAndOldJSONShapeKept() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        let body = String(repeating: "b", count: 1000)
        let request = APIRequest(name: "小 body", method: .post, url: "https://api.test/small",
                                 body: .raw(text: body, contentType: "application/json"))
        let entry = makeEntry(request: request)
        XCTAssertNil(entry.requestBodyInfo, "小 body 不产生瘦身标记")
        XCTAssertFalse(entry.isRequestBodyTruncated)
        XCTAssertEqual(entry.request.body, request.body)

        try store.append(entry)
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("requestBodyInfo"), "小 body 的历史 JSON 不写新键（与旧版一致）")
        let loaded = try XCTUnwrap(store.load().first)
        XCTAssertEqual(loaded.request, request)
        XCTAssertNil(loaded.requestBodyInfo)
        XCTAssertFalse(loaded.isRequestBodyTruncated)
    }

    // MARK: - binary

    func testBinaryBodyStripsBase64AndRecordsByteCountAndSHA() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        let data = Data((0..<12_345).map { UInt8(($0 &* 31 &+ 7) & 0xFF) })
        let base64 = data.base64EncodedString()
        let request = APIRequest(name: "二进制", method: .post, url: "https://api.test/bin",
                                 body: .binary(data: data))
        let entry = makeEntry(request: request)

        XCTAssertEqual(entry.request.body, .binary(base64: ""), "快照里只留占位，不带数据")
        XCTAssertTrue(entry.isRequestBodyTruncated)
        XCTAssertEqual(entry.requestBodyInfo?.truncated, true)
        XCTAssertEqual(entry.requestBodyInfo?.binaryStripped, true)
        XCTAssertEqual(entry.requestBodyInfo?.bodyByteCount, 12_345)
        XCTAssertEqual(entry.requestBodyInfo?.binarySHA256, BinaryBodyStorage.sha256Hex(data))

        try store.append(entry)
        let fileSize = try Data(contentsOf: store.fileURL).count
        XCTAssertLessThan(fileSize, 8 * 1024, "binary 不进历史文件（\(fileSize) 字节）")
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains(base64.prefix(32)), "base64 数据不应出现在 history.json")
        XCTAssertFalse(text.contains("\"base64\" : \"\(base64.prefix(8))"))

        let loaded = try XCTUnwrap(store.load().first)
        XCTAssertEqual(loaded.request.body, .binary(base64: ""))
        XCTAssertEqual(loaded.requestBodyInfo?.binaryStripped, true)
        XCTAssertEqual(loaded.requestBodyInfo?.binarySHA256, BinaryBodyStorage.sha256Hex(data))
        XCTAssertEqual(loaded.requestBodyInfo?.bodyByteCount, 12_345)
    }

    func testBinaryFileReferenceSnapshotFlagged() {
        let request = APIRequest(name: "文件引用", method: .post, url: "https://api.test/binfile",
                                 body: .binaryFile(path: "files/abc.bin", byteCount: 20_000, sha256: "abc123"))
        let entry = makeEntry(request: request)
        XCTAssertEqual(entry.request.body, .binaryFile(path: "files/abc.bin", byteCount: 20_000, sha256: "abc123"),
                       "引用本身保留（本来就不含数据）")
        XCTAssertTrue(entry.isRequestBodyTruncated)
        XCTAssertEqual(entry.requestBodyInfo?.binaryStripped, true)
        XCTAssertEqual(entry.requestBodyInfo?.bodyByteCount, 20_000)
        XCTAssertEqual(entry.requestBodyInfo?.binarySHA256, "abc123")
    }

    func testEmptyBinaryBodyIsNotFlagged() {
        let request = APIRequest(name: "空二进制", method: .post, url: "https://api.test/empty",
                                 body: .binary(base64: ""))
        let entry = makeEntry(request: request)
        XCTAssertNil(entry.requestBodyInfo)
        XCTAssertFalse(entry.isRequestBodyTruncated)
    }

    // MARK: - form / multipart

    func testFormAndMultipartLargeValuesLimitedToEightKBTotal() throws {
        let bigValue = String(repeating: "v", count: 5000)
        let formItems = [
            KeyValueItem(key: "a", value: bigValue),
            KeyValueItem(key: "b", value: bigValue),
            KeyValueItem(key: "c", value: bigValue)
        ]
        let formRequest = APIRequest(name: "大表单", method: .post, url: "https://api.test/form",
                                     body: .formUrlEncoded(formItems))
        let formEntry = makeEntry(request: formRequest)
        guard case .formUrlEncoded(let trimmedItems) = formEntry.request.body else {
            return XCTFail("应仍是 formUrlEncoded")
        }
        XCTAssertEqual(trimmedItems.count, 3, "字段条数保留（结构可见）")
        let total = trimmedItems.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
        XCTAssertLessThanOrEqual(total, 8192, "form 字段总长 ≤ 8 KB（实际 \(total)）")
        XCTAssertEqual(trimmedItems[0].value.utf8.count, 5000, "第一个值完整保留")
        XCTAssertTrue(trimmedItems[1].value.utf8.count > 0)
        XCTAssertEqual(formEntry.requestBodyInfo?.truncated, true)
        XCTAssertEqual(formEntry.requestBodyInfo?.bodyByteCount, formItems.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count })

        let multipartParts: [MultipartPart] = [
            .text(name: "field", value: String(repeating: "x", count: 10_000)),
            .file(name: "upload", path: "/tmp/some/file.png", contentType: "image/png")
        ]
        let multipartRequest = APIRequest(name: "大 multipart", method: .post, url: "https://api.test/mp",
                                          body: .multipart(multipartParts))
        let multipartEntry = makeEntry(request: multipartRequest)
        guard case .multipart(let trimmedParts) = multipartEntry.request.body else {
            return XCTFail("应仍是 multipart")
        }
        XCTAssertEqual(trimmedParts.count, 2)
        let multipartTotal: Int = trimmedParts.reduce(0) { sum, part in
            switch part {
            case .text(let name, let value): return sum + name.utf8.count + value.utf8.count
            case .file(let name, let path, let contentType): return sum + name.utf8.count + path.utf8.count + (contentType?.utf8.count ?? 0)
            }
        }
        XCTAssertLessThanOrEqual(multipartTotal, 8192)
        XCTAssertEqual(multipartEntry.requestBodyInfo?.truncated, true)
        XCTAssertEqual(multipartEntry.requestBodyInfo?.bodyByteCount, 10_000 + "field".utf8.count + "upload".utf8.count + "/tmp/some/file.png".utf8.count + "image/png".utf8.count)

        // 小表单原样
        let smallForm = APIRequest(name: "小表单", method: .post, url: "https://api.test/sf",
                                   body: .formUrlEncoded([KeyValueItem(key: "a", value: "1")]))
        let smallEntry = makeEntry(request: smallForm)
        XCTAssertNil(smallEntry.requestBodyInfo)
        XCTAssertEqual(smallEntry.request.body, smallForm.body)
    }

    // MARK: - GraphQL

    func testGraphQLQueryAndVariablesTruncated() throws {
        let query = String(repeating: "q", count: 10_000)
        let variables = String(repeating: "v", count: 10_000)
        let graphQL = GraphQLRequest(query: query, variables: variables, operationName: "Op")
        let request = APIRequest(name: "GQL", method: .post, url: "https://api.test/graphql", graphQL: graphQL)
        let entry = makeEntry(request: request)
        let trimmed = try XCTUnwrap(entry.request.graphQL)
        XCTAssertEqual(trimmed.query.utf8.count, 4096)
        XCTAssertEqual(trimmed.variables.utf8.count, 4096)
        XCTAssertEqual(trimmed.operationName, "Op")
        XCTAssertTrue(entry.isRequestBodyTruncated)
        XCTAssertEqual(entry.requestBodyInfo?.truncated, true)
        XCTAssertEqual(entry.requestBodyInfo?.bodyByteCount, 20_000)

        // 小的 GraphQL 不截断
        let smallGQL = GraphQLRequest(query: "{ me { id } }", variables: "{}", operationName: "")
        let smallEntry = makeEntry(request: APIRequest(name: "小 GQL", method: .post, url: "https://api.test/graphql", graphQL: smallGQL))
        XCTAssertNil(smallEntry.requestBodyInfo)
        XCTAssertEqual(smallEntry.request.graphQL, smallGQL)
    }

    // MARK: - 单条 64 KB 总字节上限

    func testEntryByteLimitTrimsHugeScript() throws {
        let request = APIRequest(
            name: "大脚本",
            method: .post,
            url: "https://api.test/script",
            body: .raw(text: "hi", contentType: "text/plain"),
            preRequestScript: String(repeating: "s", count: 200_000)
        )
        let entry = makeEntry(request: request)
        let encodedSize = try JSONCoding.encode(entry).count
        XCTAssertLessThanOrEqual(encodedSize, RequestHistorySlimming.entryByteLimit, "单条编码后应 ≤ 64 KB（实际 \(encodedSize)）")
        XCTAssertEqual(entry.request.preRequestScript.utf8.count, 2048, "脚本被裁到 2048 字节")
        XCTAssertEqual(entry.requestBodyInfo?.fieldsTrimmed, true)
        XCTAssertNotEqual(entry.requestBodyInfo?.truncated, true, "请求体本身没被裁，重放不拦")
        XCTAssertFalse(entry.isRequestBodyTruncated)
        XCTAssertEqual(entry.request.body, .raw(text: "hi", contentType: "text/plain"))
    }

    func testEntryByteLimitTrimsManyHeadersAndKeepsBodyFlag() throws {
        let headers = (0..<300).map { KeyValueItem(key: "X-H\($0)", value: String(repeating: "h", count: 2000)) }
        let request = APIRequest(
            name: "超大头",
            method: .post,
            url: "https://api.test/headers",
            headers: headers,
            body: .raw(text: String(repeating: "b", count: 6000), contentType: "text/plain")
        )
        let entry = makeEntry(request: request, responsePreview: String(repeating: "p", count: 4096))
        let encodedSize = try JSONCoding.encode(entry).count
        XCTAssertLessThanOrEqual(encodedSize, RequestHistorySlimming.entryByteLimit, "实际 \(encodedSize)")
        XCTAssertLessThanOrEqual(entry.request.headers.count, 32, "头被裁到 32 条")
        XCTAssertEqual(entry.requestBodyInfo?.fieldsTrimmed, true)
        XCTAssertTrue(entry.request.headers.allSatisfy { $0.value.utf8.count <= 1024 })
    }

    func testSlimIsIdempotent() throws {
        let bigRaw = makeEntry(request: APIRequest(name: "raw", method: .post, url: "https://api.test/r",
                                                   body: .raw(text: String(repeating: "r", count: 10_000), contentType: "text/plain")))
        XCTAssertEqual(RequestHistorySlimming.slim(bigRaw), RequestHistorySlimming.slim(RequestHistorySlimming.slim(bigRaw)))

        let binary = makeEntry(request: APIRequest(name: "bin", method: .post, url: "https://api.test/b",
                                                   body: .binary(data: Data(repeating: 0xAB, count: 5000))))
        XCTAssertEqual(RequestHistorySlimming.slim(binary), RequestHistorySlimming.slim(RequestHistorySlimming.slim(binary)))

        let scripted = makeEntry(request: APIRequest(name: "s", method: .post, url: "https://api.test/s",
                                                     preRequestScript: String(repeating: "z", count: 100_000)))
        let once = RequestHistorySlimming.slim(scripted)
        XCTAssertEqual(once, RequestHistorySlimming.slim(once))
    }

    // MARK: - 旧格式兼容 / 旧数据在下次写盘时瘦身

    func testOldEntryWithoutInfoKeyDecodesAsNotTruncated() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        let bigBody = String(repeating: "o", count: 6000)
        let raw = """
        { "schemaVersion": 1, "entries": [
          { "id": "\(UUID().uuidString)", "timestamp": "2026-12-30T10:00:00Z", "method": "POST",
            "url": "https://api.test/old",
            "request": { "name": "旧条目", "method": "POST", "url": "https://api.test/old",
                         "body": { "type": "raw", "text": "\(bigBody)", "contentType": "text/plain" } },
            "statusCode": 200 }
        ] }
        """
        try Data(raw.utf8).write(to: store.fileURL)
        let loaded = try XCTUnwrap(store.load().first)
        XCTAssertNil(loaded.requestBodyInfo, "旧条目没有新键 → nil")
        XCTAssertFalse(loaded.isRequestBodyTruncated, "truncated 默认 false")
        XCTAssertEqual(loaded.request.body, .raw(text: bigBody, contentType: "text/plain"), "加载不悄悄改旧条目")

        // 下次写盘（save）时过一遍瘦身
        try store.save([loaded])
        let resized = try Data(contentsOf: store.fileURL).count
        XCTAssertLessThan(resized, 32 * 1024, "旧大 body 在下次写盘时被瘦身（\(resized) 字节）")
        let resaved = try XCTUnwrap(store.load().first)
        XCTAssertTrue(resaved.isRequestBodyTruncated)
        XCTAssertEqual(resaved.requestBodyInfo?.bodyByteCount, 6000)
        XCTAssertEqual(resaved.request.body, .raw(text: String(repeating: "o", count: 4096), contentType: "text/plain"))
    }

    func testOldBloatedBinaryEntryIsSlimmedOnNextSave() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        let data = Data(repeating: 0x5A, count: 9000)
        let base64 = data.base64EncodedString()
        let oldEntry = RequestHistoryEntry(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000),
            request: APIRequest(name: "旧二进制", method: .post, url: "https://api.test/oldbin",
                                body: .binary(data: data))
        )
        // 模拟旧版本落盘（不经过新瘦身）：手工写 JSON，body 里带完整 base64、没有 requestBodyInfo
        let raw = """
        { "schemaVersion": 1, "entries": [
          { "id": "\(oldEntry.id.uuidString)", "timestamp": "2026-12-30T10:00:00Z", "method": "POST",
            "url": "https://api.test/oldbin",
            "request": { "name": "旧二进制", "method": "POST", "url": "https://api.test/oldbin",
                         "body": { "type": "binary", "base64": "\(base64)" } },
            "statusCode": 200 }
        ] }
        """
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        try Data(raw.utf8).write(to: store.fileURL)
        let before = try Data(contentsOf: store.fileURL).count
        XCTAssertGreaterThan(before, 10_000, "旧文件确实带着 base64")

        let loaded = try XCTUnwrap(store.load().first)
        XCTAssertFalse(loaded.isRequestBodyTruncated, "旧条目没标记")
        try store.save([loaded])
        let after = try Data(contentsOf: store.fileURL).count
        XCTAssertLessThan(after, 4 * 1024, "写盘后 base64 不再进历史（\(before) → \(after) 字节）")
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains(base64.prefix(32)))
        let resaved = try XCTUnwrap(store.load().first)
        XCTAssertTrue(resaved.isRequestBodyTruncated)
        XCTAssertEqual(resaved.requestBodyInfo?.binaryStripped, true)
        XCTAssertEqual(resaved.requestBodyInfo?.bodyByteCount, 9000)
        XCTAssertEqual(resaved.requestBodyInfo?.binarySHA256, BinaryBodyStorage.sha256Hex(data))
    }

    func testSuccessFactorySlimsLargeRequestBody() throws {
        let bigBody = String(repeating: "z", count: 64 * 1024)
        let request = APIRequest(name: "大 body 成功", method: .post, url: "https://api.test/bigok",
                                 body: .raw(text: bigBody, contentType: "application/json"))
        let response = HTTPResponse(
            statusCode: 201,
            headers: ["Content-Type": "application/json"],
            body: try ResponseBody(data: Data("{\"id\":1}".utf8)),
            durationMs: 20,
            byteCount: 8,
            finalURL: URL(string: "https://api.test/bigok")
        )
        let entry = RequestHistoryEntry.success(request: request, response: response, environment: nil)
        XCTAssertTrue(entry.isRequestBodyTruncated)
        XCTAssertEqual(entry.requestBodyInfo?.bodyByteCount, 64 * 1024)
        XCTAssertEqual(entry.request.body, .raw(text: String(repeating: "z", count: 4096), contentType: "application/json"))
        XCTAssertEqual(entry.statusCode, 201)
        XCTAssertEqual(entry.responsePreview, "{\"id\":1}")

        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        try store.append(entry)
        let size = try Data(contentsOf: store.fileURL).count
        XCTAssertLessThan(size, 32 * 1024, "64 KB body 写入后历史文件应很小（\(size) 字节）")
    }
}
