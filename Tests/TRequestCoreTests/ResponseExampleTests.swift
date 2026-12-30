import XCTest
@testable import TRequestCore

/// 保存的响应示例：`ResponseExample` 模型 / `ResponseExampleBuilder` 构造与截断 / 敏感头剔除 /
/// 二进制占位 / `ResponseExampleManager` 条数与总字节上限 / `APIRequest.examples` 编解码容错 /
/// `ProjectStore` 存取 / 历史不带示例 / OpenAPI 导出响应示例。
final class ResponseExampleTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-example-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: seconds)
    }

    private func makeResponse(
        status: Int = 200,
        headers: [String: String] = ["Content-Type": "application/json"],
        body: Data = Data("{\"ok\":true}".utf8),
        durationMs: Double = 12.5
    ) throws -> HTTPResponse {
        HTTPResponse(
            statusCode: status,
            headers: headers,
            body: try ResponseBody(data: body),
            durationMs: durationMs,
            byteCount: body.count,
            finalURL: URL(string: "https://api.test/users")
        )
    }

    // MARK: - Builder：基本构造

    func testBuilderCapturesMetadataHeadersAndTruncationFlags() throws {
        let body = Data("{\"id\":1,\"name\":\"Ada\"}".utf8)
        let response = try makeResponse(
            status: 201,
            headers: [
                "Content-Type": "application/json; charset=utf-8",
                "X-Trace": "t-1",
                "Set-Cookie": "sid=secret-cookie",
                "Authorization": "Bearer secret-token",
                "X-Api-Key": "key-123",
                "X-Request-Id": "req-9"
            ],
            body: body,
            durationMs: 42
        )
        let example = ResponseExampleBuilder.make(
            from: response,
            name: "  创建用户  ",
            requestMethod: "POST",
            requestURL: "https://user:pass@api.test/users?api_key=abc123&page=2",
            savedAt: date(1_800_000_000)
        )

        XCTAssertEqual(example.name, "创建用户", "名字去首尾空白")
        XCTAssertEqual(example.savedAt, date(1_800_000_000))
        XCTAssertEqual(example.statusCode, 201)
        XCTAssertEqual(example.statusText, "Created")
        XCTAssertEqual(example.contentType, "application/json; charset=utf-8")
        XCTAssertEqual(example.bodyKind, .json)
        XCTAssertEqual(example.bodyText, "{\"id\":1,\"name\":\"Ada\"}")
        XCTAssertFalse(example.bodyTruncated)
        XCTAssertEqual(example.bodyByteCount, body.count)
        XCTAssertEqual(example.durationMs, 42)
        XCTAssertEqual(example.requestMethod, "POST")
        XCTAssertEqual(example.requestURL, "https://user:••••@api.test/users?api_key=••••&page=2", "URL 快照脱敏：userinfo 密码与敏感 query 值")

        // 响应头：敏感名整条丢弃，只记条数；其余按名字不区分大小写排序。
        XCTAssertEqual(example.headers.map(\.name), ["Content-Type", "X-Request-Id", "X-Trace"])
        XCTAssertFalse(example.headers.contains { $0.name == "Set-Cookie" || $0.name == "Authorization" || $0.name == "X-Api-Key" })
        XCTAssertEqual(example.omittedSensitiveHeaderCount, 3)
        XCTAssertFalse(example.headers.contains { $0.value.contains("secret-cookie") })
    }

    func testBuilderUnknownStatusHasNoStatusTextAndEmptyNameFallsBack() throws {
        let example = ResponseExampleBuilder.make(from: try makeResponse(status: 299), name: "   ")
        XCTAssertNil(example.statusText)
        XCTAssertEqual(example.statusCode, 299)
        XCTAssertEqual(example.name, "示例")
        XCTAssertNil(example.requestMethod)
        XCTAssertNil(example.requestURL)
    }

    // MARK: - Builder：截断

    func testBuilderTruncatesBodyTo16KBWithoutSplittingMultibyteCharacters() throws {
        // 6000 个「汉」= 18000 字节；16384 / 3 = 5461 个整字（16383 字节）
        let text = String(repeating: "汉", count: 6000)
        let body = Data(text.utf8)
        XCTAssertEqual(body.count, 18000)
        let response = try makeResponse(headers: ["Content-Type": "text/plain; charset=utf-8"], body: body)

        let example = ResponseExampleBuilder.make(from: response, name: "大响应")
        XCTAssertTrue(example.bodyTruncated)
        XCTAssertEqual(example.bodyByteCount, 18000, "bodyByteCount 是原始响应体字节数")
        XCTAssertEqual(example.bodyText.utf8.count, 16383)
        XCTAssertEqual(example.bodyText.count, 5461)
        XCTAssertTrue(example.bodyText.allSatisfy { $0 == "汉" }, "不劈多字节字符，前缀全是完整汉字")
        XCTAssertTrue(text.hasPrefix(example.bodyText), "是原文的 UTF-8 前缀")
        XCTAssertNotNil(String(data: Data(example.bodyText.utf8), encoding: .utf8))
        XCTAssertEqual(example.bodyKind, .text)
    }

    func testBuilderReadsOnlyPrefixNotWholeBody() throws {
        let bigBody = Data(String(repeating: "a", count: 1_000_000).utf8)
        let response = try makeResponse(headers: ["Content-Type": "text/plain"], body: bigBody)
        let example = ResponseExampleBuilder.make(from: response, name: "大响应")
        XCTAssertEqual(example.bodyText.utf8.count, ResponseExampleLimits.default.maxBodyBytes)
        XCTAssertTrue(example.bodyTruncated)
        XCTAssertEqual(example.bodyByteCount, 1_000_000)
        XCTAssertLessThanOrEqual(response.body.totalBytesRead, 16384 + 4096, "只读分类前缀 + 正文前缀，不整份进内存")
    }

    func testBuilderBodyExactlyAtLimitIsNotTruncated() throws {
        let body = Data(String(repeating: "a", count: 16 * 1024).utf8)
        let example = ResponseExampleBuilder.make(
            from: try makeResponse(headers: ["Content-Type": "text/plain"], body: body),
            name: "刚好 16KB"
        )
        XCTAssertFalse(example.bodyTruncated)
        XCTAssertEqual(example.bodyText.utf8.count, 16 * 1024)
    }

    // MARK: - Builder：二进制 / 图片占位

    func testBuilderStoresOnlyMetadataForBinaryAndImageResponses() throws {
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x02, 0x03])
        let image = ResponseExampleBuilder.make(
            from: try makeResponse(headers: ["Content-Type": "image/png"], body: pngBytes),
            name: "头像"
        )
        XCTAssertEqual(image.bodyKind, .image)
        XCTAssertEqual(image.bodyText, "", "图片不存字节")
        XCTAssertFalse(image.bodyTruncated)
        XCTAssertEqual(image.bodyByteCount, pngBytes.count)
        XCTAssertEqual(image.contentType, "image/png")

        let binaryBytes = Data([0x00, 0x01, 0x02, 0xFF, 0xFE])
        let binary = ResponseExampleBuilder.make(
            from: try makeResponse(headers: ["Content-Type": "application/octet-stream"], body: binaryBytes),
            name: "下载"
        )
        XCTAssertEqual(binary.bodyKind, .binary)
        XCTAssertEqual(binary.bodyText, "")
        XCTAssertFalse(binary.bodyTruncated)
        XCTAssertEqual(binary.bodyByteCount, binaryBytes.count)

        // 没有 Content-Type、字节也不是合法 UTF-8 → 同样按二进制占位（不存乱码）
        let unknown = ResponseExampleBuilder.make(
            from: try makeResponse(headers: [:], body: Data([0xFF, 0xFE, 0xFD, 0x80])),
            name: "未知"
        )
        XCTAssertEqual(unknown.bodyKind, .binary)
        XCTAssertEqual(unknown.bodyText, "")
    }

    func testBuilderEmptyBody() throws {
        let example = ResponseExampleBuilder.make(from: try makeResponse(status: 204, body: Data()), name: "无内容")
        XCTAssertEqual(example.statusCode, 204)
        XCTAssertEqual(example.statusText, "No Content")
        XCTAssertEqual(example.bodyText, "")
        XCTAssertEqual(example.bodyByteCount, 0)
        XCTAssertFalse(example.bodyTruncated)
    }

    // MARK: - Manager：条数 / 总字节上限

    func testAddEvictsOldestWhenExceedingExampleCount() {
        let limits = ResponseExampleLimits(maxBodyBytes: 16 * 1024, maxExamplesPerRequest: 3, maxTotalBytesPerRequest: 100 * 1024)
        var list: [ResponseExample] = []
        for index in 0..<5 {
            let example = ResponseExample(
                name: "示例 \(index + 1)",
                savedAt: date(1_000 + Double(index)),
                statusCode: 200,
                bodyText: "body-\(index)"
            )
            let outcome = ResponseExampleManager.add(example, to: list, limits: limits)
            XCTAssertEqual(outcome.examples.count, min(index + 1, 3))
            list = outcome.examples
            if index >= 3 {
                XCTAssertEqual(outcome.evictedCount, 1, "第 \(index + 1) 条起每次淘汰 1 条最旧的")
            } else {
                XCTAssertEqual(outcome.evictedCount, 0)
            }
        }
        XCTAssertEqual(list.map(\.name), ["示例 3", "示例 4", "示例 5"], "淘汰最旧的，新加的保留")
        XCTAssertEqual(list.map(\.id), Array(list.map(\.id)), "id 唯一")
        XCTAssertEqual(Set(list.map(\.id)).count, 3)
    }

    func testAddEvictsOldestWhenExceedingTotalByteLimit() {
        let limits = ResponseExampleLimits(maxBodyBytes: 1024, maxExamplesPerRequest: 20, maxTotalBytesPerRequest: 4096)
        let base = date(2_000)
        var list: [ResponseExample] = []
        for index in 0..<6 {
            let example = ResponseExample(
                name: "示例 \(index + 1)",
                savedAt: base.addingTimeInterval(Double(index)),
                statusCode: 200,
                bodyText: String(repeating: "x", count: 1024)
            )
            let outcome = ResponseExampleManager.add(example, to: list, limits: limits)
            XCTAssertLessThanOrEqual(outcome.totalBytes, limits.maxTotalBytesPerRequest, "总字节数不超过上限")
            XCTAssertEqual(outcome.totalBytes, ResponseExampleManager.totalBytes(outcome.examples))
            XCTAssertTrue(outcome.examples.contains { $0.id == outcome.added.id }, "刚新增的永远保留")
            list = outcome.examples
        }
        XCTAssertLessThan(list.count, 6, "总字节超限时确实淘汰了旧示例")
        XCTAssertTrue(list.contains { $0.name == "示例 6" })
        XCTAssertFalse(list.contains { $0.name == "示例 1" }, "最旧的被淘汰")
        // 保留的顺序按 savedAt 递增
        XCTAssertEqual(list.map(\.savedAt), list.map(\.savedAt).sorted())
    }

    func testAddKeepsNewExampleEvenWhenItAloneExceedsTotalByteLimit() {
        let limits = ResponseExampleLimits(maxBodyBytes: 8192, maxExamplesPerRequest: 20, maxTotalBytesPerRequest: 1024)
        let old = ResponseExample(name: "旧", savedAt: date(10), statusCode: 200, bodyText: "old")
        let outcome = ResponseExampleManager.add(
            ResponseExample(name: "新", savedAt: date(20), statusCode: 200, bodyText: String(repeating: "y", count: 4096)),
            to: [old],
            limits: limits
        )
        XCTAssertEqual(outcome.examples.map(\.name), ["新"], "超总上限也只留刚新增的那条")
        XCTAssertEqual(outcome.evictedCount, 1)
    }

    func testAddNormalizesOversizedBodyText() {
        let text = String(repeating: "字", count: 8000) // 24000 字节
        let outcome = ResponseExampleManager.add(
            ResponseExample(name: "手改超限", statusCode: 200, bodyText: text, bodyByteCount: 24000),
            to: []
        )
        let added = outcome.added
        XCTAssertTrue(added.bodyTruncated)
        XCTAssertEqual(added.bodyText.utf8.count, 16 * 1024 - 1, "16384 内最长的 3 字节汉字前缀（5461 字 = 16383 字节）")
        XCTAssertTrue(text.hasPrefix(added.bodyText))
        XCTAssertEqual(added.bodyByteCount, 24000)
        XCTAssertEqual(outcome.examples.count, 1)
        XCTAssertEqual(outcome.evictedCount, 0)
    }

    func testAddReplacesDuplicateID() {
        let existing = ResponseExample(id: UUID(), name: "旧", savedAt: date(1), statusCode: 200, bodyText: "a")
        var incoming = ResponseExample(name: "新", savedAt: date(2), statusCode: 200, bodyText: "b")
        incoming.id = existing.id
        let outcome = ResponseExampleManager.add(incoming, to: [existing])
        XCTAssertEqual(outcome.examples.count, 2)
        XCTAssertNotEqual(outcome.added.id, existing.id, "撞 id 时换新 id，数组内 id 唯一")
        XCTAssertEqual(outcome.examples.first?.id, existing.id)
    }

    // MARK: - Manager：删除 / 重命名

    func testRemoveAndRename() {
        let first = ResponseExample(name: "示例 1", savedAt: date(1), statusCode: 200, bodyText: "a")
        let second = ResponseExample(name: "示例 2", savedAt: date(2), statusCode: 200, bodyText: "b")
        let list = [first, second]

        XCTAssertEqual(ResponseExampleManager.remove(id: first.id, from: list).map(\.id), [second.id])
        XCTAssertEqual(ResponseExampleManager.remove(id: UUID(), from: list), list, "删除不存在的 id 原样返回")

        let renamed = ResponseExampleManager.rename(id: second.id, name: "  成功响应  ", in: list)
        XCTAssertEqual(renamed?.map(\.name), ["示例 1", "成功响应"])
        XCTAssertNil(ResponseExampleManager.rename(id: second.id, name: "   ", in: list), "空名字拒绝")
        XCTAssertNil(ResponseExampleManager.rename(id: UUID(), name: "不存在", in: list))
        // 允许重名
        let duplicateName = ResponseExampleManager.rename(id: second.id, name: "示例 1", in: list)
        XCTAssertEqual(duplicateName?.map(\.name), ["示例 1", "示例 1"])
    }

    // MARK: - Codable 容错

    func testExampleCodableRoundTrip() throws {
        let example = ResponseExample(
            name: "示例 1",
            savedAt: date(1_800_000_000),
            statusCode: 200,
            statusText: "OK",
            headers: [ResponseExampleHeader(name: "Content-Type", value: "application/json")],
            omittedSensitiveHeaderCount: 1,
            contentType: "application/json",
            bodyKind: .json,
            bodyText: "{\"ok\":true}",
            bodyTruncated: true,
            bodyByteCount: 40000,
            durationMs: 33.5,
            requestMethod: "GET",
            requestURL: "https://api.test/users?api_key=••••"
        )
        let data = try JSONCoding.encode(example)
        let decoded = try JSONCoding.decode(ResponseExample.self, from: data)
        XCTAssertEqual(decoded, example)
        XCTAssertEqual(try JSONCoding.encode(decoded), data, "再编码字节一致")
    }

    func testAPIRequestExamplesDecodeSkipsBadEntriesAndToleratesMissingFields() throws {
        let json = """
        {
          "name": "带示例",
          "url": "https://api.test/users",
          "examples": [
            "坏条目是字符串",
            123,
            {"foo": "bar"},
            {"name": "好示例", "savedAt": "2026-12-30T10:00:00Z", "statusCode": 200, "unknownKey": 1},
            {"name": "只有名字", "statusCode": "not-a-number", "bodyTruncated": "yes", "bodyKind": "weird"},
            {"savedAt": "2026-12-30T11:00:00Z", "statusCode": 404, "bodyText": "missing name"}
          ]
        }
        """
        let request = try JSONCoding.decode(APIRequest.self, from: Data(json.utf8))
        XCTAssertEqual(request.examples.count, 3, "3 个坏条目跳过，3 个好条目保留")
        XCTAssertEqual(request.examples[0].name, "好示例")
        XCTAssertEqual(request.examples[0].statusCode, 200)
        XCTAssertEqual(request.examples[0].bodyKind, .text, "缺 bodyKind 回退 .text")
        XCTAssertEqual(request.examples[0].savedAt, ISO8601DateFormatter().date(from: "2026-12-30T10:00:00Z"))
        XCTAssertEqual(request.examples[1].name, "只有名字")
        XCTAssertEqual(request.examples[1].statusCode, 0, "坏类型回退 0")
        XCTAssertFalse(request.examples[1].bodyTruncated)
        XCTAssertEqual(request.examples[2].name, "示例", "缺 name 回退默认名")
        XCTAssertEqual(request.examples[2].statusCode, 404)
        XCTAssertEqual(request.examples[2].bodyText, "missing name")

        // examples 不是数组 → 空数组，不抛错
        let wrongType = try JSONCoding.decode(APIRequest.self, from: Data(#"{"name":"x","examples":{"a":1}}"#.utf8))
        XCTAssertEqual(wrongType.examples, [])
    }

    func testAPIRequestWithoutExamplesKeepsOldJSONBytesAndDoesNotWriteKey() throws {
        let original = APIRequest(name: "旧请求", method: .get, url: "https://api.test/users")
        XCTAssertEqual(original.examples, [])
        let encoded = try JSONCoding.encode(original)
        XCTAssertFalse(String(data: encoded, encoding: .utf8)!.contains("\"examples\""), "没有示例不写 examples 键")
        let decoded = try JSONCoding.decode(APIRequest.self, from: encoded)
        XCTAssertEqual(decoded, original)
        XCTAssertEqual(try JSONCoding.encode(decoded), encoded, "解码再编码字节不变")
    }

    // MARK: - ProjectStore 存取

    func testProjectStoreRoundTripsExamples() throws {
        let root = makeTemporaryDirectory()
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        let example = ResponseExample(
            name: "示例 1",
            savedAt: date(1_800_000_000),
            statusCode: 200,
            statusText: "OK",
            headers: [ResponseExampleHeader(name: "Content-Type", value: "application/json")],
            contentType: "application/json",
            bodyKind: .json,
            bodyText: "{\"ok\":true}",
            bodyByteCount: 11,
            durationMs: 9,
            requestMethod: "GET",
            requestURL: "https://api.test/users"
        )
        let request = APIRequest(name: "列用户", method: .get, url: "https://api.test/users", examples: [example])
        let collection = CollectionGroup(name: "用户", items: [.request(request)])
        try store.save(collection: collection)

        var loading = store
        let loaded = loading.listCollections()
        XCTAssertTrue(loading.warnings.isEmpty)
        XCTAssertEqual(loaded, [collection])
        XCTAssertEqual(loaded.first?.request(withID: request.id)?.examples, [example])

        let fileText = try String(contentsOf: root.appendingPathComponent("collections/\(collection.id.uuidString).json"), encoding: .utf8)
        XCTAssertTrue(fileText.contains("\"examples\""))
        XCTAssertTrue(fileText.contains("示例 1"))
    }

    // MARK: - 历史不带示例

    func testHistoryEntryStripsExamplesAndReplayHasNone() {
        let example = ResponseExample(name: "示例 1", statusCode: 200, bodyText: "{\"ok\":true}")
        let request = APIRequest(name: "带示例", method: .get, url: "https://api.test/users", examples: [example])
        let entry = RequestHistoryEntry(request: request, statusCode: 200)
        XCTAssertEqual(entry.request.examples, [], "历史快照不保存响应示例")
        XCTAssertEqual(entry.replayRequest.examples, [])
        XCTAssertFalse(entry.isRequestBodyTruncated, "示例不计入历史瘦身")
        // 原请求不受影响
        XCTAssertEqual(request.examples.count, 1)
    }

    // MARK: - OpenAPI 导出

    func testOpenAPIExporterMapsFirstExportableExampleToResponse() throws {
        let jsonExample = ResponseExample(
            name: "成功响应",
            savedAt: date(1),
            statusCode: 200,
            contentType: "application/json",
            bodyKind: .json,
            bodyText: "{\"id\":1,\"name\":\"Ada\"}"
        )
        let request = APIRequest(
            name: "Get user",
            method: .get,
            url: "https://api.example.com/users/1",
            examples: [jsonExample]
        )
        let result = OpenAPIExporter.export(collection: CollectionGroup(name: "users", items: [.request(request)]))
        let doc = OpenAPIJSON.parse(result.json).value
        let response = doc?.member("paths")?.member("/users/1")?.member("get")?.member("responses")?.member("200")
        XCTAssertEqual(response?.string("description"), "成功响应")
        let media = response?.member("content")?.member("application/json")
        XCTAssertEqual(media?.member("example")?.member("name")?.stringValue, "Ada")
        XCTAssertEqual(media?.member("schema")?.string("type"), "object")
        XCTAssertTrue(result.warnings.isEmpty)
    }

    func testOpenAPIExporterSkipsTruncatedAndNon2xxExamplesAndKeepsFallback() throws {
        let truncated = ResponseExample(
            name: "截断的",
            savedAt: date(1),
            statusCode: 200,
            bodyKind: .json,
            bodyText: "{\"partial\":",
            bodyTruncated: true
        )
        let textExample = ResponseExample(
            name: "纯文本",
            savedAt: date(2),
            statusCode: 201,
            contentType: "text/plain",
            bodyKind: .text,
            bodyText: "created"
        )
        let failed = ResponseExample(
            name: "错误",
            savedAt: date(3),
            statusCode: 500,
            bodyKind: .json,
            bodyText: "{\"error\":\"boom\"}"
        )
        let request = APIRequest(
            name: "Create user",
            method: .post,
            url: "https://api.example.com/users",
            examples: [truncated, textExample, failed]
        )
        let result = OpenAPIExporter.export(collection: CollectionGroup(name: "users", items: [.request(request)]))
        let doc = OpenAPIJSON.parse(result.json).value
        let responses = doc?.member("paths")?.member("/users")?.member("post")?.member("responses")
        XCTAssertNil(responses?.member("200"), "截断的示例不导出")
        XCTAssertNil(responses?.member("500"), "非 2xx 示例不导出")
        let response = responses?.member("201")
        XCTAssertEqual(response?.string("description"), "纯文本")
        XCTAssertEqual(response?.member("content")?.member("text/plain")?.member("example"), .string("created"))

        // 只有不可导出的示例时回退到默认的 200 OK
        let onlyBad = APIRequest(
            name: "Ping",
            method: .get,
            url: "https://api.example.com/ping",
            examples: [ResponseExample(name: "空", statusCode: 200, bodyKind: .text, bodyText: "  ")]
        )
        let fallbackDoc = OpenAPIJSON.parse(OpenAPIExporter.export(
            collection: CollectionGroup(name: "users", items: [.request(onlyBad)])
        ).json).value
        XCTAssertEqual(
            fallbackDoc?.member("paths")?.member("/ping")?.member("get")?.member("responses")?.member("200")?.string("description"),
            "OK"
        )
    }
}
