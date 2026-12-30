import XCTest
@testable import TRequestCore

/// 请求历史存储（`.trequest/history/history.json`）：追加 / 读回顺序 / 上限裁剪 / 坏文件容错 /
/// 响应预览截断 / 工厂方法 / 搜索匹配。全部在临时目录里跑，不碰真实项目。
final class RequestHistoryStoreTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-history-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func date(_ iso: String) -> Date {
        let formatter = ISO8601DateFormatter()
        return formatter.date(from: iso)!
    }

    private func makeEntry(
        id: UUID = UUID(),
        timestamp: Date,
        method: HTTPMethod = .get,
        url: String = "https://api.test/users",
        name: String = "列用户",
        environmentName: String? = nil,
        statusCode: Int? = 200,
        errorMessage: String? = nil
    ) -> RequestHistoryEntry {
        RequestHistoryEntry(
            id: id,
            timestamp: timestamp,
            method: method,
            request: APIRequest(name: name, method: method, url: url),
            finalURL: url,
            environmentID: nil,
            environmentName: environmentName,
            statusCode: statusCode,
            durationMs: 12.5,
            byteCount: 34,
            errorMessage: errorMessage,
            responsePreview: "{\"ok\":true}",
            responseContentType: "application/json"
        )
    }

    // MARK: - 追加 / 读回 / 持久化

    func testAppendPrependsNewestFirstAndPersistsToDisk() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        XCTAssertEqual(store.fileURL.path, root.appendingPathComponent(".trequest/history/history.json").path)
        XCTAssertEqual(store.load(), [], "还没有文件时返回空列表")

        let older = makeEntry(timestamp: date("2026-12-30T09:00:00Z"), url: "https://api.test/older")
        let newer = makeEntry(timestamp: date("2026-12-30T10:00:00Z"), url: "https://api.test/newer")

        let afterFirst = try store.append(older)
        XCTAssertEqual(afterFirst.map(\.id), [older.id])
        let afterSecond = try store.append(newer)
        XCTAssertEqual(afterSecond.map(\.id), [newer.id, older.id], "新记录排最前")

        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))
        let reopened = RequestHistoryStore(projectRootURL: root)
        XCTAssertEqual(reopened.load().map(\.id), [newer.id, older.id], "重新打开读回同样顺序")

        // 文件是带 schemaVersion 的 JSON（JSONCoding 格式化输出，日期 ISO8601）
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertTrue(text.contains("\"schemaVersion\" : 1"))
        XCTAssertTrue(text.contains("\"entries\""))
        XCTAssertTrue(text.contains("2026-12-30T10:00:00Z"))
    }

    func testRoundTripPreservesRequestSnapshotAndSummary() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        let environment = APIEnvironment(name: "QA")
        let request = APIRequest(
            name: "创建用户",
            method: .post,
            url: "https://api.test/users",
            queryItems: [KeyValueItem(key: "dryRun", value: "1")],
            headers: [
                KeyValueItem(key: "Content-Type", value: "application/json"),
                // 非敏感名（值里的占位符原样保留；敏感头另见 HistoryRedactionTests）
                KeyValueItem(key: "X-Trace", value: "trace-{{trace}}"),
                KeyValueItem(key: "X-Off", value: "no", enabled: false)
            ],
            body: .raw(text: "{\"name\":\"alice\"}", contentType: "application/json"),
            auth: .credentialRef("cred-1")
        )
        let entry = RequestHistoryEntry(
            timestamp: date("2026-12-30T11:22:33Z"),
            method: .post,
            request: request,
            finalURL: "https://api.test/users?dryRun=1",
            environmentID: environment.id,
            environmentName: environment.name,
            statusCode: 201,
            durationMs: 123.45,
            byteCount: 256,
            errorMessage: nil,
            responsePreview: "{\"id\":1}",
            responseContentType: "application/json"
        )
        try store.append(entry)

        let loaded = try XCTUnwrap(store.load().first)
        XCTAssertEqual(loaded.id, entry.id)
        XCTAssertEqual(loaded.timestamp, entry.timestamp)
        XCTAssertEqual(loaded.method, .post)
        XCTAssertEqual(loaded.request, request, "请求快照（头 / 参数 / 请求体 / 认证引用）原样保留")
        XCTAssertEqual(loaded.finalURL, "https://api.test/users?dryRun=1")
        XCTAssertEqual(loaded.environmentID, environment.id)
        XCTAssertEqual(loaded.environmentName, "QA")
        XCTAssertEqual(loaded.statusCode, 201)
        XCTAssertEqual(loaded.durationMs, 123.45)
        XCTAssertEqual(loaded.byteCount, 256)
        XCTAssertNil(loaded.errorMessage)
        XCTAssertEqual(loaded.responsePreview, "{\"id\":1}")
        XCTAssertEqual(loaded.responseContentType, "application/json")
    }

    func testAppendSameIDReplacesInsteadOfDuplicating() throws {
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory())
        let id = UUID()
        let first = makeEntry(id: id, timestamp: date("2026-12-30T09:00:00Z"), url: "https://api.test/first")
        let replacement = makeEntry(id: id, timestamp: date("2026-12-30T10:00:00Z"), url: "https://api.test/second")
        try store.append(first)
        let entries = try store.append(replacement)
        XCTAssertEqual(entries.map(\.id), [id])
        XCTAssertEqual(entries.first?.request.url, "https://api.test/second")
    }

    // MARK: - 上限裁剪

    func testLimitTrimsOldestEntries() throws {
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory(), limit: 3)
        var ids: [UUID] = []
        for index in 0..<5 {
            let id = UUID()
            ids.append(id)
            let entry = makeEntry(
                id: id,
                timestamp: date("2026-12-30T0\(index):00:00Z"),
                url: "https://api.test/\(index)"
            )
            let entries = try store.append(entry)
            XCTAssertLessThanOrEqual(entries.count, 3, "任何时候都不超过上限")
        }
        let loaded = store.load()
        XCTAssertEqual(loaded.map(\.id), Array(ids.suffix(3).reversed()), "只留最近 3 条，最旧的被丢掉")
        XCTAssertFalse(loaded.contains { $0.id == ids[0] })
        XCTAssertFalse(loaded.contains { $0.id == ids[1] })
    }

    func testDefaultLimitIsTwoHundred() throws {
        XCTAssertEqual(RequestHistoryStore.defaultLimit, 200)
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory())
        XCTAssertEqual(store.limit, 200)
        // 灌 205 条：文件里只留最近 200 条
        for index in 0..<205 {
            let entry = makeEntry(
                timestamp: date("2026-12-30T00:00:00Z").addingTimeInterval(Double(index)),
                url: "https://api.test/\(index)"
            )
            try store.append(entry)
        }
        XCTAssertEqual(store.load().count, 200)
        XCTAssertEqual(store.load().first?.request.url, "https://api.test/204")
        XCTAssertEqual(store.load().last?.request.url, "https://api.test/5")
    }

    func testSaveTrimsToLimitToo() throws {
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory(), limit: 2)
        let entries = (0..<4).map { makeEntry(timestamp: date("2026-12-30T00:00:00Z").addingTimeInterval(Double($0))) }
        try store.save(entries)
        // save 认为传入列表已经是「新 → 旧」：只保留前 2 条；load 再按时间倒序返回
        XCTAssertEqual(store.load().map(\.id), [entries[1].id, entries[0].id], "save 只保留列表前 limit 条")
        XCTAssertFalse(store.load().contains { $0.id == entries[2].id || $0.id == entries[3].id })
    }

    // MARK: - 坏文件容错

    func testCorruptOrMissingFileFallsBackToEmpty() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        XCTAssertEqual(store.load(), [], "文件不存在 → 空")

        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        try Data("这不是 JSON {{{".utf8).write(to: store.fileURL)
        XCTAssertEqual(store.load(), [], "坏文件 → 空列表，不抛错")

        // 坏文件之后还能正常追加（覆盖成合法文件）
        let entry = makeEntry(timestamp: date("2026-12-30T09:00:00Z"))
        let entries = try store.append(entry)
        XCTAssertEqual(entries.map(\.id), [entry.id])
        XCTAssertEqual(store.load().map(\.id), [entry.id])
    }

    func testWrongShapeFileFallsBackToEmpty() throws {
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory())
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        for raw in ["{\"entries\":\"nope\"}", "123", "\"hello\"", "{\"entries\":{}}"] {
            try Data(raw.utf8).write(to: store.fileURL)
            XCTAssertEqual(store.load(), [], "结构不对 → 空：\(raw)")
        }
    }

    func testBadEntriesSkippedButGoodEntriesKept() throws {
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory())
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        let raw = """
        {
          "schemaVersion": 1,
          "entries": [
            { "id": "\(UUID().uuidString)", "timestamp": "2026-12-30T10:00:00Z", "method": "POST",
              "request": { "name": "好的", "method": "POST", "url": "https://api.test/good" }, "statusCode": 201 },
            "不是对象",
            42,
            null,
            { "id": "\(UUID().uuidString)", "timestamp": "2026-12-30T09:00:00Z", "method": "GET",
              "request": { "name": "另一条好的", "method": "GET", "url": "https://api.test/also-good" } }
          ]
        }
        """
        try Data(raw.utf8).write(to: store.fileURL)
        let loaded = store.load()
        XCTAssertEqual(loaded.count, 2, "坏条目被跳过，好条目保留")
        XCTAssertEqual(loaded.map(\.request.name), ["好的", "另一条好的"])
        XCTAssertEqual(loaded.first?.method, .post)
        XCTAssertEqual(loaded.first?.statusCode, 201)
    }

    func testMinimalEntryToleratesMissingFields() throws {
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory())
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        let raw = #"{ "entries": [ { "url": "https://api.test/minimal" } ] }"#
        try Data(raw.utf8).write(to: store.fileURL)
        let loaded = store.load()
        XCTAssertEqual(loaded.count, 1)
        let entry = try XCTUnwrap(loaded.first)
        XCTAssertNotNil(entry.id)
        XCTAssertEqual(entry.timestamp, .distantPast)
        XCTAssertEqual(entry.method, .get, "缺 method 回退 GET")
        XCTAssertEqual(entry.request.url, "https://api.test/minimal")
        XCTAssertNil(entry.statusCode)
        XCTAssertNil(entry.responsePreview)
        XCTAssertNil(entry.errorMessage)
        XCTAssertEqual(entry.displayURL, "https://api.test/minimal", "没有 finalURL 时 displayURL 回退原 URL")
    }

    func testBareArrayFileIsTolerated() throws {
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory())
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        let raw = """
        [
          { "timestamp": "2026-12-30T08:00:00Z", "method": "GET", "url": "https://api.test/a", "statusCode": 200 },
          { "timestamp": "2026-12-30T09:00:00Z", "method": "GET", "url": "https://api.test/b", "statusCode": 500 }
        ]
        """
        try Data(raw.utf8).write(to: store.fileURL)
        let loaded = store.load()
        XCTAssertEqual(loaded.map(\.displayURL), ["https://api.test/b", "https://api.test/a"], "裸数组也认，且按时间倒序")
    }

    func testOutOfOrderFileIsSortedNewestFirst() throws {
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory())
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        let raw = """
        { "entries": [
          { "timestamp": "2026-12-30T07:00:00Z", "request": { "url": "https://api.test/old" } },
          { "timestamp": "2026-12-30T12:00:00Z", "request": { "url": "https://api.test/new" } },
          { "timestamp": "2026-12-30T09:00:00Z", "request": { "url": "https://api.test/mid" } }
        ] }
        """
        try Data(raw.utf8).write(to: store.fileURL)
        XCTAssertEqual(store.load().map(\.displayURL), [
            "https://api.test/new", "https://api.test/mid", "https://api.test/old"
        ])
    }

    // MARK: - 删除 / 清空

    func testRemoveDeletesSingleEntry() throws {
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory())
        let a = makeEntry(timestamp: date("2026-12-30T09:00:00Z"), url: "https://api.test/a")
        let b = makeEntry(timestamp: date("2026-12-30T10:00:00Z"), url: "https://api.test/b")
        let c = makeEntry(timestamp: date("2026-12-30T11:00:00Z"), url: "https://api.test/c")
        try store.append(a)
        try store.append(b)
        try store.append(c)

        let remaining = try store.remove(id: b.id)
        XCTAssertEqual(remaining.map(\.id), [c.id, a.id])
        XCTAssertEqual(store.load().map(\.id), [c.id, a.id], "删除已落盘")

        // 删不存在的 id：不报错、不改动
        let unchanged = try store.remove(id: UUID())
        XCTAssertEqual(unchanged.map(\.id), [c.id, a.id])
    }

    func testClearRemovesFile() throws {
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory())
        try store.append(makeEntry(timestamp: date("2026-12-30T09:00:00Z")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))
        try store.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        XCTAssertEqual(store.load(), [])
        XCTAssertNoThrow(try store.clear(), "文件已不在时清空也不报错")
    }

    // MARK: - 响应预览（不存完整响应体）

    func testPreviewTruncatesToCharacterLimit() {
        let body = Data(String(repeating: "a", count: 10_000).utf8)
        let preview = RequestHistoryPreview.make(contentType: "text/plain", body: body)
        XCTAssertEqual(preview?.count, RequestHistoryEntry.previewCharacterLimit)
        XCTAssertEqual(preview?.count, 4096)
        XCTAssertTrue(preview?.hasPrefix("aaaa") ?? false)
        XCTAssertEqual(RequestHistoryEntry.previewCharacterLimit, 4096)

        // 自定义更小的上限：按 Character 截断，不切开多字节字符
        let emojiBody = Data("a😀😀".utf8)   // 1 + 4 + 4 字节
        XCTAssertEqual(RequestHistoryPreview.make(contentType: "text/plain", body: emojiBody, characterLimit: 2), "a😀")
        XCTAssertEqual(RequestHistoryPreview.make(contentType: "text/plain", body: emojiBody, characterLimit: 10), "a😀😀")
        XCTAssertNil(RequestHistoryPreview.make(contentType: "text/plain", body: emojiBody, characterLimit: 0))
    }

    func testPreviewSkipsBinaryEmptyAndInvalidUTF8() {
        XCTAssertNil(RequestHistoryPreview.make(contentType: "application/json", body: Data()), "空响应不存预览")
        XCTAssertNil(RequestHistoryPreview.make(contentType: "application/octet-stream", body: Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x1A])), "含 NUL/控制字符 → 二进制不存")
        XCTAssertNil(RequestHistoryPreview.make(contentType: "image/png", body: Data([0xFF, 0xFE, 0xFD])), "非法 UTF-8 → 不存乱码")
        // 文本（含 \t \n \r）正常保留
        XCTAssertEqual(RequestHistoryPreview.make(contentType: "application/json", body: Data("{\n\t\"a\": 1\r\n}".utf8)), "{\n\t\"a\": 1\r\n}")
    }

    func testPerformanceFriendlyOnHugeBody() {
        // 20MB 文本 body：预览只读前 4KB，结果仍 ≤ 4096 字符
        let body = Data(String(repeating: "x", count: 20 * 1024 * 1024).utf8)
        let started = Date()
        let preview = RequestHistoryPreview.make(contentType: "text/plain", body: body)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(preview?.count, 4096)
        XCTAssertLessThan(elapsed, 1.0, "大响应体不应整段解码成字符串")
    }

    // MARK: - 工厂方法

    func testSuccessFactoryStoresSummaryAndPreviewOnly() throws {
        let environment = APIEnvironment(name: "Staging")
        let request = APIRequest(name: "拉数据", method: .get, url: "https://api.test/data")
        let bigBody = Data(String(repeating: "y", count: 50_000).utf8)
        let response = HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "text/plain"],
            body: try ResponseBody(data: bigBody),
            durationMs: 88.8,
            byteCount: 50_000,
            finalURL: URL(string: "https://api.test/data?page=2")
        )
        let timestamp = date("2026-12-30T12:00:00Z")
        let entry = RequestHistoryEntry.success(request: request, response: response, environment: environment, timestamp: timestamp)

        XCTAssertEqual(entry.timestamp, timestamp)
        XCTAssertEqual(entry.method, .get)
        XCTAssertEqual(entry.request, request)
        XCTAssertEqual(entry.finalURL, "https://api.test/data?page=2")
        XCTAssertEqual(entry.environmentID, environment.id)
        XCTAssertEqual(entry.environmentName, "Staging")
        XCTAssertEqual(entry.statusCode, 200)
        XCTAssertEqual(entry.durationMs, 88.8)
        XCTAssertEqual(entry.byteCount, 50_000, "大小记的是完整响应体字节数")
        XCTAssertNil(entry.errorMessage)
        XCTAssertEqual(entry.responsePreview?.count, 4096, "预览截断到 4096 字符")
        XCTAssertEqual(entry.responseContentType, "text/plain")
        XCTAssertTrue(entry.isSuccessStatus)
        XCTAssertFalse(entry.isFailure)

        // 落盘后文件远小于原始响应体（不存完整响应体）
        let store = RequestHistoryStore(projectRootURL: makeTemporaryDirectory())
        try store.append(entry)
        let fileSize = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.size] as? Int ?? 0
        XCTAssertGreaterThan(fileSize, 4096)
        XCTAssertLessThan(fileSize, 20_000, "50KB 响应体不应进历史文件（\(fileSize) 字节）")
    }

    func testSuccessFactoryWithBinaryOr4xxResponse() throws {
        let request = APIRequest(name: "错", method: .post, url: "https://api.test/bad")
        let binary = HTTPResponse(
            statusCode: 404,
            headers: ["Content-Type": "image/png"],
            body: try ResponseBody(data: Data([0x89, 0x50, 0x00, 0x01])),
            durationMs: 10,
            byteCount: 4,
            finalURL: nil
        )
        let entry = RequestHistoryEntry.success(request: request, response: binary, environment: nil)
        XCTAssertEqual(entry.statusCode, 404, "4xx 是状态码，不是错误")
        XCTAssertFalse(entry.isSuccessStatus)
        XCTAssertFalse(entry.isFailure, "有状态码就不算网络失败")
        XCTAssertNil(entry.responsePreview, "二进制响应不存预览")
        XCTAssertNil(entry.environmentName)
        XCTAssertNil(entry.environmentID)
        XCTAssertNil(entry.finalURL)
    }

    func testFailureFactory() {
        let environment = APIEnvironment(name: "Dev")
        let request = APIRequest(name: "连不上", method: .get, url: "https://api.test/down")
        let entry = RequestHistoryEntry.failure(
            request: request,
            errorMessage: "请求失败：无法连接到服务器",
            durationMs: 5000,
            environment: environment,
            finalURL: "https://api.test/down"
        )
        XCTAssertNil(entry.statusCode)
        XCTAssertNil(entry.byteCount)
        XCTAssertNil(entry.responsePreview)
        XCTAssertEqual(entry.errorMessage, "请求失败：无法连接到服务器")
        XCTAssertEqual(entry.durationMs, 5000)
        XCTAssertEqual(entry.environmentName, "Dev")
        XCTAssertEqual(entry.finalURL, "https://api.test/down")
        XCTAssertTrue(entry.isFailure)
        XCTAssertFalse(entry.isSuccessStatus)
    }

    // MARK: - 搜索匹配

    func testMatchesSearchText() {
        let entry = RequestHistoryEntry(
            timestamp: date("2026-12-30T09:00:00Z"),
            method: .post,
            request: APIRequest(name: "创建用户", method: .post, url: "https://api.test/users"),
            finalURL: "https://api.test/v2/users?dryRun=1",
            environmentName: "Staging",
            statusCode: 422,
            durationMs: 12,
            byteCount: 30,
            errorMessage: nil,
            responsePreview: "{}"
        )
        XCTAssertTrue(entry.matches(searchText: ""))
        XCTAssertTrue(entry.matches(searchText: "   "))
        XCTAssertTrue(entry.matches(searchText: "post"), "方法（大小写不敏感）")
        XCTAssertTrue(entry.matches(searchText: "POST"))
        XCTAssertTrue(entry.matches(searchText: "创建"), "请求名")
        XCTAssertTrue(entry.matches(searchText: "v2/users"), "最终 URL")
        XCTAssertTrue(entry.matches(searchText: "staging"), "环境名")
        XCTAssertTrue(entry.matches(searchText: "422"), "状态码")
        XCTAssertFalse(entry.matches(searchText: "get"))
        XCTAssertFalse(entry.matches(searchText: "users 不存在"))

        let failureEntry = RequestHistoryEntry(
            request: APIRequest(name: "失败", method: .get, url: "https://api.test/x"),
            errorMessage: "请求失败：超时"
        )
        XCTAssertTrue(failureEntry.matches(searchText: "超时"), "错误信息也参与搜索")
    }

    // MARK: - 载入时请求名去重

    func testUniqueRequestName() {
        XCTAssertEqual(RequestHistoryEditing.uniqueRequestName("列用户", existing: []), "列用户")
        XCTAssertEqual(RequestHistoryEditing.uniqueRequestName("列用户", existing: ["别的"]), "列用户")
        XCTAssertEqual(RequestHistoryEditing.uniqueRequestName("列用户", existing: ["列用户"]), "列用户 2")
        XCTAssertEqual(RequestHistoryEditing.uniqueRequestName("列用户", existing: ["列用户", "列用户 2"]), "列用户 3")
        XCTAssertEqual(RequestHistoryEditing.uniqueRequestName("  ", existing: []), "历史请求")
        XCTAssertEqual(RequestHistoryEditing.uniqueRequestName("  列用户 ", existing: []), "列用户", "去掉首尾空白")
    }

    // MARK: - 增量追加（Q3 / N4）：不重读整份文件

    func testAppendUsingExistingListDoesNotReadFile() throws {
        let root = makeTemporaryDirectory()
        let stats = IOStats()
        let store = RequestHistoryStore(projectRootURL: root, stats: stats)

        // 先写两条进去
        var entries = try store.append(makeEntry(timestamp: date("2026-12-30T01:00:00Z")), to: [])
        entries = try store.append(makeEntry(timestamp: date("2026-12-30T01:01:00Z")), to: entries)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(stats.fileReads, 0, "用内存列表追加不该重读文件")
        XCTAssertEqual(stats.fileWrites, 2)

        // 第三条：仍然 0 次读盘、只写 1 次
        entries = try store.append(makeEntry(timestamp: date("2026-12-30T01:02:00Z")), to: entries)
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(stats.fileReads, 0)
        XCTAssertEqual(stats.fileWrites, 3)
        XCTAssertEqual(entries.map(\.timestamp), [
            date("2026-12-30T01:02:00Z"), date("2026-12-30T01:01:00Z"), date("2026-12-30T01:00:00Z")
        ], "新 → 旧倒序")

        // 对照：旧的 `append(_:)` 重载每次都要 load() 一次
        let legacyStats = IOStats()
        let legacy = RequestHistoryStore(projectRootURL: root, stats: legacyStats)
        _ = try legacy.append(makeEntry(timestamp: date("2026-12-30T01:03:00Z")))
        XCTAssertEqual(legacyStats.fileReads, 1, "旧重载会整份重读（这条路径 App 已不再用）")
        XCTAssertEqual(legacyStats.fileWrites, 1)
    }

    func testAppendUsingExistingListReplacesSameIDAndKeepsOrder() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        let sharedID = UUID()
        let first = makeEntry(id: sharedID, timestamp: date("2026-12-30T01:00:00Z"))
        let other = makeEntry(timestamp: date("2026-12-30T01:01:00Z"))
        var entries = try store.append(first, to: [])
        entries = try store.append(other, to: entries)
        XCTAssertEqual(entries.map(\.id), [other.id, sharedID])

        // 同 id 再来一条：替换并置顶（不重复）
        let replacement = makeEntry(id: sharedID, timestamp: date("2026-12-30T01:02:00Z"))
        entries = try store.append(replacement, to: entries)
        XCTAssertEqual(entries.map(\.id), [sharedID, other.id])
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(RequestHistoryStore(projectRootURL: root).load().map(\.id), [sharedID, other.id])
    }

    func testManyAppendsUsingExistingListKeepLimitAndReloadAcrossStores() throws {
        let root = makeTemporaryDirectory()
        let stats = IOStats()
        let store = RequestHistoryStore(projectRootURL: root, limit: 200, stats: stats)
        let base = date("2026-12-30T00:00:00Z")
        var entries: [RequestHistoryEntry] = []
        // 250 次连续追加（超过 200 上限）：每次只用内存列表，不重读文件
        for index in 0..<250 {
            let entry = makeEntry(timestamp: base.addingTimeInterval(Double(index)))
            entries = try store.append(entry, to: entries)
        }
        XCTAssertEqual(stats.fileReads, 0, "250 次追加一次都没重读历史文件")
        XCTAssertEqual(stats.fileWrites, 250)
        XCTAssertEqual(entries.count, 200, "超过上限丢最旧")
        XCTAssertEqual(entries.first?.timestamp, base.addingTimeInterval(249))
        XCTAssertEqual(entries.last?.timestamp, base.addingTimeInterval(50))

        // 跨进程 / 重开：新 store 实例从盘上读回同样的 200 条（格式没变，仍是 history.json）
        let reopened = RequestHistoryStore(projectRootURL: root)
        let loaded = reopened.load()
        XCTAssertEqual(loaded.count, 200)
        XCTAssertEqual(loaded.map(\.id), entries.map(\.id), "倒序与内容一致")
        XCTAssertEqual(loaded.first?.timestamp, base.addingTimeInterval(249))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".trequest/history/history.json").path))

        // 写放大：写盘字节数 = 每份文件大小 × 次数（不是「读 + 解码 + 重编码」的放大）；
        // 单次写盘的字节数随条目数增长但有上限（200 条封顶）。
        XCTAssertGreaterThan(stats.bytesWritten, 0)
        let fileSize = try Data(contentsOf: reopened.fileURL).count
        let lastWriteSize = try JSONCoding.encode(RequestHistoryFile(entries: entries.map(HistoryRedaction.sanitize))).count
        XCTAssertGreaterThanOrEqual(lastWriteSize, fileSize - 1, "最后一次写的字节数与盘上文件一致")
    }

    // MARK: - 历史脱敏后的重放（安全 App 侧接线）

    func testReplayRequestDropsRedactedPlaceholdersButKeepsOtherHeaders() {
        let request = APIRequest(
            name: "重放",
            method: .get,
            url: "https://api.test/me",
            queryItems: [
                KeyValueItem(key: "api_key", value: "k-123"),
                KeyValueItem(key: "page", value: "2")
            ],
            headers: [
                KeyValueItem(key: "Authorization", value: "Bearer secret-token"),
                KeyValueItem(key: "X-Trace", value: "trace-1")
            ]
        )
        let entry = RequestHistoryEntry(request: request, statusCode: 200)
        let sanitized = HistoryRedaction.sanitize(entry)
        // 盘上的（脱敏）快照里敏感值是占位符
        XCTAssertEqual(sanitized.request.headers.first(where: { $0.key == "Authorization" })?.value, HistoryRedaction.redactedValue)
        // replayRequest 去掉占位符、保留其它
        let replay = entry.replayRequest
        XCTAssertNil(replay.headers.first { $0.key == "Authorization" }, "脱敏占位符不带去重放")
        XCTAssertEqual(replay.headers.first(where: { $0.key == "X-Trace" })?.value, "trace-1")
        XCTAssertNil(replay.queryItems.first { $0.key == "api_key" })
        XCTAssertEqual(replay.queryItems.first(where: { $0.key == "page" })?.value, "2")
    }
}
