import XCTest
@testable import TRequestCore

/// 安全审计 M2：历史敏感信息脱敏（请求头 / URL query / userinfo）+ 历史文件权限。
final class HistoryRedactionTests: XCTestCase {

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-tests-history-redaction-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - 敏感名判定

    func testSensitiveNameSegments() {
        let sensitive = [
            "Authorization", "authorization", "PROXY-AUTHORIZATION", "Cookie", "Set-Cookie",
            "X-Api-Key", "api-key", "apikey", "X-Auth-Token", "X-Amz-Security-Token",
            "X-Client-Secret", "X-Password", "X-Session-Id", "x-sessionid", "X-Sig", "signature",
            "token", "access_token", "api_key", "key", "secret", "password"
        ]
        for name in sensitive {
            XCTAssertTrue(HistoryRedaction.isSensitiveName(name), "应判定为敏感：\(name)")
        }
        let safe = ["Content-Type", "X-Trace", "X-Request-Id", "X-Monkey", "Accept", "User-Agent", "", "  "]
        for name in safe {
            XCTAssertFalse(HistoryRedaction.isSensitiveName(name), "不应判定为敏感：\(name)")
        }
    }

    // MARK: - 请求快照脱敏

    private func makeRequest() -> APIRequest {
        APIRequest(
            name: "带敏感头",
            method: .post,
            url: "https://api.test/users?api_key=abc123&page=2",
            queryItems: [
                KeyValueItem(key: "access_token", value: "tok-query"),
                KeyValueItem(key: "page", value: "1"),
                KeyValueItem(key: "token", value: "")
            ],
            headers: [
                KeyValueItem(key: "Authorization", value: "Bearer secret-token"),
                KeyValueItem(key: "Proxy-Authorization", value: "Basic cHJveHk="),
                KeyValueItem(key: "Cookie", value: "sid=abc"),
                KeyValueItem(key: "X-Api-Key", value: "key-123"),
                KeyValueItem(key: "X-Client-Secret", value: "s3cr3t"),
                KeyValueItem(key: "X-Trace", value: "t-1"),
                KeyValueItem(key: "Content-Type", value: "application/json"),
                KeyValueItem(key: "X-Lite", value: "not-a-secret-name"),
                KeyValueItem(key: "Authorization-Lite", value: "lite-secret"),
                KeyValueItem(key: "X-Empty-Secret", value: "")
            ],
            body: .rawJSON("{\"a\":1}")
        )
    }

    func testRedactRequestHeadersAndQueryItems() {
        let request = makeRequest()
        let redacted = HistoryRedaction.redact(request)

        func value(_ name: String) -> String? {
            redacted.headers.first { $0.key == name }?.value
        }
        XCTAssertEqual(value("Authorization"), "••••")
        XCTAssertEqual(value("Proxy-Authorization"), "••••")
        XCTAssertEqual(value("Cookie"), "••••")
        XCTAssertEqual(value("X-Api-Key"), "••••")
        XCTAssertEqual(value("X-Client-Secret"), "••••")
        XCTAssertEqual(value("X-Trace"), "t-1", "普通头原样保留")
        XCTAssertEqual(value("Content-Type"), "application/json")
        XCTAssertEqual(value("X-Lite"), "not-a-secret-name", "名字不含独立敏感段，不误伤")
        XCTAssertEqual(value("Authorization-Lite"), "••••", "含 authorization 段（哪怕带后缀）就算敏感")
        XCTAssertEqual(redacted.headers.count, request.headers.count, "保留字段名，只替换值")
        XCTAssertEqual(redacted.headers.map(\.id), request.headers.map(\.id), "条目 id / 顺序不变")

        let query = redacted.queryItems
        XCTAssertEqual(query.first { $0.key == "access_token" }?.value, "••••")
        XCTAssertEqual(query.first { $0.key == "page" }?.value, "1")
        XCTAssertEqual(query.first { $0.key == "token" }?.value, "", "空值没有可脱敏的内容，保持原样")
        XCTAssertEqual(redacted.url, "https://api.test/users?api_key=••••&page=2", "URL 里敏感 query 值掩码，其它参数原样")
        // 请求体 / 方法 / 名字不建议脱敏（无法判定），原样保留
        XCTAssertEqual(redacted.body, request.body)
        XCTAssertEqual(redacted.method, request.method)
        XCTAssertEqual(redacted.name, request.name)
    }

    func testRedactIsIdempotent() {
        let once = HistoryRedaction.redact(makeRequest())
        let twice = HistoryRedaction.redact(once)
        XCTAssertEqual(once, twice)
        XCTAssertEqual(HistoryRedaction.maskURL(once.url), once.url)
    }

    func testMaskURLQueryNamesAndFragments() {
        XCTAssertEqual(
            HistoryRedaction.maskURL("https://api.test/x?token=t1&refresh_token=r1&id_token=i&api_key=k&key=k2&secret=s&password=p&sig=sg&signature=si&page=3#frag?token=keep"),
            "https://api.test/x?token=••••&refresh_token=••••&id_token=••••&api_key=••••&key=••••&secret=••••&password=••••&sig=••••&signature=••••&page=3#frag?token=keep",
            "fragment 不是 query，不动"
        )
        XCTAssertEqual(HistoryRedaction.maskURL("https://api.test/x?api%5Fkey=abc"), "https://api.test/x?api%5Fkey=••••", "百分号编码的参数名解码后判定")
        XCTAssertEqual(HistoryRedaction.maskURL("https://api.test/x?page=1"), "https://api.test/x?page=1")
        XCTAssertEqual(HistoryRedaction.maskURL("https://api.test/x"), "https://api.test/x")
        XCTAssertEqual(HistoryRedaction.maskURL("https://api.test/x?"), "https://api.test/x?")
    }

    func testMaskURLUserInfoPassword() {
        XCTAssertEqual(
            HistoryRedaction.maskURL("https://alice:hunter2@api.test/x?page=1"),
            "https://alice:••••@api.test/x?page=1"
        )
        XCTAssertEqual(
            HistoryRedaction.maskURL("https://alice@api.test/x"),
            "https://alice@api.test/x",
            "没有密码的 userinfo 不动"
        )
        XCTAssertEqual(
            HistoryRedaction.maskURL("https://api.test/x?email=a@b.test"),
            "https://api.test/x?email=a@b.test",
            "query 里的 @ 不是 userinfo"
        )
    }

    // MARK: - 历史条目 / 落盘

    private func makeEntry(request: APIRequest? = nil) -> RequestHistoryEntry {
        let request = request ?? makeRequest()
        return RequestHistoryEntry(
            timestamp: Date(timeIntervalSince1970: 1_787_000_000),
            method: request.method,
            url: request.url,
            request: request,
            finalURL: "https://api.test/users?api_key=abc123&page=2&secret=xyz",
            environmentName: "Prod",
            statusCode: 200,
            durationMs: 12,
            byteCount: 10,
            errorMessage: nil,
            responsePreview: "{\"ok\":true}",
            responseContentType: "application/json"
        )
    }

    func testEntryInitRedactsSnapshotURLAndFinalURL() {
        let request = makeRequest()
        let entry = RequestHistoryEntry(request: request, finalURL: "https://api.test/users?api_key=abc123&page=2")
        XCTAssertEqual(entry.request.headers.first { $0.key == "Authorization" }?.value, "••••")
        XCTAssertEqual(entry.request.url, "https://api.test/users?api_key=••••&page=2")
        XCTAssertEqual(entry.url, "https://api.test/users?api_key=••••&page=2")
        XCTAssertEqual(entry.finalURL, "https://api.test/users?api_key=••••&page=2")
        // 传进来的原对象不被改动
        XCTAssertEqual(request.headers.first { $0.key == "Authorization" }?.value, "Bearer secret-token")
    }

    func testReplayRequestDropsRedactedHeadersAndQueryItems() {
        let entry = makeEntry()
        let replay = entry.replayRequest
        XCTAssertNil(replay.headers.first { $0.key == "Authorization" }, "重放不带旧凭据，也不带占位符")
        XCTAssertNil(replay.headers.first { $0.key == "Cookie" })
        XCTAssertNil(replay.queryItems.first { $0.key == "access_token" })
        XCTAssertEqual(replay.headers.first { $0.key == "X-Trace" }?.value, "t-1")
        XCTAssertEqual(replay.queryItems.first { $0.key == "page" }?.value, "1")
        // 原快照里占位符还在（界面展示用）
        XCTAssertEqual(entry.request.headers.first { $0.key == "Authorization" }?.value, "••••")
    }

    func testPrepareSkipsRedactedSnapshotEvenWithoutReplayRequest() throws {
        let entry = makeEntry()
        let preparation = try RequestPreparer.prepare(entry.request, environment: nil)
        XCTAssertNil(preparation.headerValue(for: "Authorization"))
        XCTAssertNil(preparation.headerValue(for: "Cookie"))
        XCTAssertEqual(preparation.headerValue(for: "X-Trace"), "t-1")
        XCTAssertTrue(preparation.warnings.contains { $0.contains("Authorization") && $0.contains("脱敏占位符") }, "\(preparation.warnings)")
        XCTAssertTrue(preparation.warnings.contains { $0.contains("api_key") && $0.contains("脱敏占位符") }, "\(preparation.warnings)")
        let query = URLComponents(url: preparation.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertNil(query.first { $0.name == "access_token" })
        XCTAssertEqual(query.first { $0.name == "page" }?.value, "2")
    }

    func testHistoryFileOnDiskContainsNoSecrets() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        let entry = makeEntry()
        try store.append(entry)

        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        for secret in ["secret-token", "cHJveHk=", "sid=abc", "key-123", "s3cr3t", "abc123", "tok-query", "xyz"] {
            XCTAssertFalse(text.contains(secret), "历史文件不该含明文「\(secret)」")
        }
        XCTAssertTrue(text.contains("••••"))
        XCTAssertTrue(text.contains("Authorization"))

        let loaded = try XCTUnwrap(store.load().first { $0.id == entry.id })
        XCTAssertEqual(loaded.request.headers.first { $0.key == "Authorization" }?.value, "••••")
        XCTAssertEqual(loaded.finalURL, "https://api.test/users?api_key=••••&page=2&secret=••••")
        XCTAssertEqual(loaded.responsePreview, "{\"ok\":true}", "响应预览（只是响应体文本）保留")
    }

    func testLegacyPlaintextHistoryIsRedactedOnLoadAndRewrittenOnSave() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        let legacyJSON = """
        {
          "schemaVersion" : 1,
          "entries" : [
            {
              "id" : "11111111-1111-1111-1111-111111111111",
              "timestamp" : "2026-12-30T10:00:00Z",
              "method" : "GET",
              "url" : "https://api.test/x?api_key=legacy-plain-key",
              "request" : {
                "name" : "旧历史",
                "method" : "GET",
                "url" : "https://api.test/x?api_key=legacy-plain-key",
                "headers" : [
                  { "key" : "Authorization", "value" : "Bearer legacy-plain-token", "enabled" : true }
                ]
              },
              "finalURL" : "https://api.test/x?api_key=legacy-plain-key",
              "statusCode" : 200
            }
          ]
        }
        """
        try legacyJSON.write(to: store.fileURL, atomically: true, encoding: .utf8)

        // 读出来就是脱敏后的内存值
        let loaded = try XCTUnwrap(store.load().first)
        XCTAssertEqual(loaded.request.headers.first { $0.key == "Authorization" }?.value, "••••")
        XCTAssertEqual(loaded.finalURL, "https://api.test/x?api_key=••••")
        XCTAssertEqual(loaded.url, "https://api.test/x?api_key=••••")

        // 再写一次盘 → 磁盘上的旧明文被替换
        try store.save(store.load())
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("legacy-plain-token"))
        XCTAssertFalse(text.contains("legacy-plain-key"))
        XCTAssertTrue(text.contains("••••"))
    }

    // MARK: - .trequest 权限

    func testHistoryFileAndDirectoryPermissions() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        try store.append(makeEntry())
        XCTAssertEqual(SecureFilePermissions.permissions(of: store.directoryURL), 0o700)
        XCTAssertEqual(SecureFilePermissions.permissions(of: store.directoryURL.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(SecureFilePermissions.permissions(of: store.fileURL), 0o600)
    }

    func testLegacyHistoryPermissionsAreFixedOnLoad() throws {
        let root = makeTemporaryDirectory()
        let store = RequestHistoryStore(projectRootURL: root)
        try FileManager.default.createDirectory(at: store.directoryURL, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directoryURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: store.directoryURL.deletingLastPathComponent().path)
        try Data("{\"schemaVersion\":1,\"entries\":[]}".utf8).write(to: store.fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.fileURL.path)
        XCTAssertEqual(SecureFilePermissions.permissions(of: store.fileURL), 0o644)

        _ = store.load()

        XCTAssertEqual(SecureFilePermissions.permissions(of: store.directoryURL), 0o700)
        XCTAssertEqual(SecureFilePermissions.permissions(of: store.directoryURL.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(SecureFilePermissions.permissions(of: store.fileURL), 0o600)
    }
}
