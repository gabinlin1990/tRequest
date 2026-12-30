import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// Cookie Jar App 接线：`AppModel` 持有项目级 jar（`.trequest/cookies.json` 加载 / 保存 / 清空 / 换项目隔离）、
/// 「自动管理 Cookie」开关（默认开；关掉不传 jar）、发送 / SSE / Runner 都带 jar、重放照常带 jar；
/// 以及响应头 tab「Set-Cookie（N 条）」展示的纯逻辑（`ResponseCookieSupport`）。
/// 全部在临时目录里跑：HTTP 走 `URLProtocol` stub，SSE 走本机 `SSEAppTestServer`，不弹窗口、不启 GUI。
@MainActor
final class CookieAppModelTests: XCTestCase {

    private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        HistoryStubURLProtocol.reset()
    }

    // MARK: - 夹具

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-cookie-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    /// 独立偏好 suite（不碰真实 `UserDefaults.standard` 里的 `cookieJarEnabled`）。
    private func makeDefaults() -> UserDefaults {
        let suite = "trequest-app-cookie-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return defaults
    }

    private func makeModel(_ root: URL, defaults: UserDefaults? = nil) -> AppModel {
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        model.networkSettingsProvider = { NetworkSettings() }
        model.cookieDefaults = defaults ?? makeDefaults()
        model.openOrCreateProject(at: root)
        return model
    }

    private func waitUntil(timeout: TimeInterval = 4, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func stub(
        headers: [String: String] = ["Content-Type": "text/plain"],
        body: String = "ok"
    ) -> HistoryStubURLProtocol.Stub {
        .init(statusCode: 200, headers: headers, body: Data(body.utf8))
    }

    private func cookiesFileURL(_ root: URL) -> URL {
        root.appendingPathComponent(".trequest/cookies.json")
    }

    // MARK: - 响应 Cookie 展示纯逻辑（ResponseCookieSupport）

    func testResponseCookieRowsParseMultipleHeadersAndAttributes() throws {
        let url = URL(string: "https://example.com/app/page")!
        let rows = ResponseCookieSupport.rows(
            setCookieHeaders: [
                "sid=abc123; Path=/; HttpOnly; SameSite=Lax",
                "pref=dark; Max-Age=3600; Domain=.example.com; Secure; Path=/app"
            ],
            requestURL: url,
            now: fixedNow
        )
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map(\.id), [0, 1])
        XCTAssertEqual(rows.map(\.parsed), [true, true])

        let sid = try XCTUnwrap(rows.first)
        XCTAssertEqual(sid.name, "sid")
        XCTAssertEqual(sid.value, "abc123")
        XCTAssertEqual(sid.displayValue, "abc123")
        XCTAssertEqual(sid.raw, "sid=abc123; Path=/; HttpOnly; SameSite=Lax")
        XCTAssertTrue(sid.attributes.contains("Path=/"), "\(sid.attributes)")
        XCTAssertTrue(sid.attributes.contains("Domain=example.com（仅主机）"), "没写 Domain → 仅主机：\(sid.attributes)")
        XCTAssertTrue(sid.attributes.contains("会话 Cookie"), "没写过期 → 会话 Cookie：\(sid.attributes)")
        XCTAssertTrue(sid.attributes.contains("HttpOnly"))
        XCTAssertTrue(sid.attributes.contains("SameSite=Lax"))
        XCTAssertFalse(sid.attributes.contains("Secure"))

        let pref = try XCTUnwrap(rows.last)
        XCTAssertEqual(pref.name, "pref")
        XCTAssertEqual(pref.value, "dark")
        XCTAssertTrue(pref.attributes.contains("Domain=example.com"), "写了 Domain → 非仅主机：\(pref.attributes)")
        XCTAssertTrue(pref.attributes.contains("Secure"))
        XCTAssertTrue(pref.attributes.contains("Path=/app"))
        XCTAssertTrue(pref.attributes.contains { $0.hasPrefix("过期 ") }, "Max-Age 转成过期时间：\(pref.attributes)")
        XCTAssertFalse(pref.attributes.contains("会话 Cookie"))
        XCTAssertFalse(pref.attributes.contains("SameSite=Lax"))
    }

    func testResponseCookieLongValueIsTruncatedForDisplay() {
        let longValue = String(repeating: "x", count: 200)
        let rows = ResponseCookieSupport.rows(
            setCookieHeaders: ["token=\(longValue); Path=/"],
            requestURL: URL(string: "https://api.test/")!
        )
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].value, longValue, "完整值保留在 value 里")
        XCTAssertEqual(rows[0].displayValue.count, ResponseCookieSupport.maxValueLength + 1, "截断到上限 + 省略号")
        XCTAssertTrue(rows[0].displayValue.hasSuffix("…"))
        XCTAssertTrue(rows[0].displayValue.hasPrefix("xxxx"))
    }

    func testResponseCookieInvalidHeaderIsShownRaw() throws {
        let rows = ResponseCookieSupport.rows(
            setCookieHeaders: ["=noname; Path=/", "sid=1; Path=/"],
            requestURL: URL(string: "https://api.test/")!
        )
        XCTAssertEqual(rows.count, 2)
        XCTAssertFalse(rows[0].parsed, "非法 Set-Cookie 解析失败 → 原样显示")
        XCTAssertEqual(rows[0].raw, "=noname; Path=/")
        XCTAssertEqual(rows[0].displayValue, "=noname; Path=/")
        XCTAssertTrue(rows[0].attributes.isEmpty)
        XCTAssertEqual(rows[0].name, "")
        XCTAssertTrue(rows[1].parsed)
        XCTAssertEqual(rows[1].name, "sid")
    }

    func testResponseCookieRowsAreEmptyWithoutHeaders() {
        let rows = ResponseCookieSupport.rows(setCookieHeaders: [], requestURL: URL(string: "https://api.test/")!)
        XCTAssertTrue(rows.isEmpty, "普通响应没有 Set-Cookie → 不显示小节")
    }

    func testResponseCookieRowsWithoutFinalURLFallBackToRaw() throws {
        let rows = ResponseCookieSupport.rows(setCookieHeaders: ["sid=abc123; Path=/"], requestURL: nil)
        XCTAssertEqual(rows.count, 1)
        XCTAssertFalse(rows[0].parsed, "拿不到请求 URL → 无法判定 domain / 默认 path → 原样显示")
        XCTAssertEqual(rows[0].displayValue, "sid=abc123; Path=/")
    }

    func testResponseCookieExpiredAttribute() throws {
        let rows = ResponseCookieSupport.rows(
            setCookieHeaders: ["old=1; Expires=Thu, 01 Jan 1970 00:00:01 GMT"],
            requestURL: URL(string: "https://api.test/")!,
            now: fixedNow
        )
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertTrue(row.attributes.contains { $0.hasPrefix("已过期（") }, "过去的过期时间标已过期：\(row.attributes)")
    }

    func testResponseCookieSectionTitle() {
        XCTAssertEqual(ResponseCookieSupport.title(count: 0), "Set-Cookie（0 条）")
        XCTAssertEqual(ResponseCookieSupport.title(count: 3), "Set-Cookie（3 条）")
    }

    // MARK: - 开关（默认开 / 关掉不传 jar）

    func testCookieJarEnabledDefaultsToTrueAndPersistsInDefaults() {
        let defaults = makeDefaults()
        let root = makeTemporaryDirectory()
        let model = makeModel(root, defaults: defaults)
        XCTAssertTrue(model.cookieJarEnabled, "「自动管理 Cookie」默认开")
        XCTAssertTrue(model.cookieJarForSending() === model.cookieJar, "开着 → 发送用项目 jar")

        model.cookieJarEnabled = false
        XCTAssertFalse(model.cookieJarEnabled)
        XCTAssertNil(model.cookieJarForSending(), "关掉 → 不传 jar")
        XCTAssertEqual(defaults.object(forKey: AppModel.cookieJarEnabledKey) as? Bool, false)

        // 另一个 AppModel 读同一个偏好 suite：关掉的设置保持
        let second = makeModel(makeTemporaryDirectory(), defaults: defaults)
        XCTAssertFalse(second.cookieJarEnabled)
        XCTAssertNil(second.cookieJarForSending())
    }

    // MARK: - 发送：存 / 带 / 落盘

    func testSendStoresResponseCookieInJarAndSavesProjectFile() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/login"
        HistoryStubURLProtocol.reset(stub(headers: [
            "Content-Type": "text/plain",
            "Set-Cookie": "sid=abc123; Max-Age=3600; Path=/"
        ]))

        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "发送应完成")
        XCTAssertNil(model.responseError)

        XCTAssertEqual(model.cookieCount, 1, "响应 Set-Cookie 存进 jar 并刷新计数")
        XCTAssertEqual(model.cookieJar.cookies(for: "api.test").map(\.nameValue), ["sid=abc123"])
        XCTAssertEqual(model.response?.setCookieHeaders, ["sid=abc123; Max-Age=3600; Path=/"], "响应的 Set-Cookie 原样留在响应上供展示")

        let file = cookiesFileURL(root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "响应后 jar 落盘到 <项目>/.trequest/cookies.json")
        let loaded = CookieJar()
        loaded.load(from: file)
        XCTAssertEqual(loaded.cookies(for: "api.test").map(\.nameValue), ["sid=abc123"])
    }

    func testSendWithoutSetCookieDoesNotCreateCookieFile() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/plain"
        HistoryStubURLProtocol.reset(stub())
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(model.cookieCount, 0)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: cookiesFileURL(root).path),
            "响应没有 Set-Cookie：不凭空建 .trequest/cookies.json（不碰项目目录）"
        )
    }

    func testSecondSendCarriesCookieFromProjectJar() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/login"
        HistoryStubURLProtocol.reset(stub(headers: ["Set-Cookie": "sid=abc123; Path=/"]))
        model.send()
        let first = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(first)
        XCTAssertEqual(model.cookieCount, 1)

        model.draftURL = "https://api.test/me"
        HistoryStubURLProtocol.reset(stub())
        model.send()
        let second = await waitUntil { !model.isSending && model.response != nil && model.historyEntries.count == 2 }
        XCTAssertTrue(second)
        let request = try XCTUnwrap(HistoryStubURLProtocol.requests.last)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sid=abc123", "第二次请求自动带上 jar 里的 Cookie")
    }

    func testManualCookieHeaderWinsAndJarStillStoresNewCookie() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/me"
        model.draftHeaders = [KeyValueItem(key: "Cookie", value: "manual=1")]
        HistoryStubURLProtocol.reset(stub(headers: ["Set-Cookie": "sess=2; Path=/"]))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)

        let request = try XCTUnwrap(HistoryStubURLProtocol.requests.last)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "manual=1", "手写 Cookie 头优先，不被 jar 覆盖")
        XCTAssertEqual(model.cookieJar.cookies(for: "api.test").map(\.nameValue), ["sess=2"], "响应里的新 cookie 照样存进 jar")
    }

    func testDisabledCookieJarIsNotPassedAndStoresNothing() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.cookieJarEnabled = false
        // jar 里先塞一条（模拟之前存的）：关掉时不能带出去
        XCTAssertGreaterThan(model.cookieJar.store(setCookieHeaders: ["old=1; Max-Age=3600; Path=/"], for: URL(string: "https://api.test/")!), 0)
        model.newRequest()
        model.draftURL = "https://api.test/me"
        HistoryStubURLProtocol.reset(stub(headers: ["Set-Cookie": "sid=abc123; Path=/"]))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)

        let request = try XCTUnwrap(HistoryStubURLProtocol.requests.last)
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"), "关掉时请求不带 jar 的 Cookie")
        XCTAssertEqual(model.cookieJar.cookies(for: "api.test").map(\.nameValue), ["old=1"], "关掉时响应 Set-Cookie 不存进 jar")
        let loaded = CookieJar()
        loaded.load(from: cookiesFileURL(root))
        XCTAssertEqual(loaded.cookies(for: "api.test").map(\.nameValue), ["old=1"], "磁盘上的 jar 也不会多出响应里的 sid")
    }

    func testReplayHistoryEntryAlsoCarriesCookieFromJar() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/login"
        HistoryStubURLProtocol.reset(stub(headers: ["Set-Cookie": "sid=abc123; Path=/"]))
        model.send()
        let first = await waitUntil { !model.isSending && model.response != nil && model.historyEntries.count == 1 }
        XCTAssertTrue(first)
        let entryID = try XCTUnwrap(model.historyEntries.first?.id)

        HistoryStubURLProtocol.reset(stub())
        XCTAssertTrue(model.replayHistoryEntry(id: entryID))
        let replayed = await waitUntil { !model.isSending && model.response != nil && model.historyEntries.count == 2 }
        XCTAssertTrue(replayed)
        let request = try XCTUnwrap(HistoryStubURLProtocol.requests.last)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sid=abc123", "历史重放同样走项目 jar")
    }

    // MARK: - 项目级生命周期：持久化 / 隔离 / 清空 / 坏文件

    func testCookieJarPersistsAcrossProjectReopen() async throws {
        let root = makeTemporaryDirectory()
        let defaults = makeDefaults()
        let model = makeModel(root, defaults: defaults)
        model.newRequest()
        model.draftURL = "https://api.test/login"
        HistoryStubURLProtocol.reset(stub(headers: ["Set-Cookie": "sid=abc123; Max-Age=3600; Path=/"]))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(model.cookieCount, 1)

        // 重开项目（新 AppModel）：jar 从 `.trequest/cookies.json` 读回
        let reopened = makeModel(root, defaults: defaults)
        XCTAssertEqual(reopened.cookieCount, 1, "重开项目后 Cookie 还在")
        XCTAssertEqual(reopened.cookieJar.cookies(for: "api.test").map(\.nameValue), ["sid=abc123"])
        XCTAssertEqual(reopened.cookieJar.cookieHeader(for: URL(string: "https://api.test/me")!), "sid=abc123")
    }

    func testSessionCookieIsNotPersistedToDisk() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/login"
        HistoryStubURLProtocol.reset(stub(headers: ["Set-Cookie": "sid=session-only; Path=/"]))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(model.cookieCount, 1, "会话 cookie 在内存 jar 里")
        let loaded = CookieJar()
        loaded.load(from: cookiesFileURL(root))
        XCTAssertEqual(loaded.count, 0, "会话 cookie 不落盘（CookieJar.save 只写持久 cookie）")
    }

    func testCookieJarIsIsolatedBetweenProjects() async throws {
        let rootA = makeTemporaryDirectory()
        let rootB = makeTemporaryDirectory()
        let defaults = makeDefaults()
        let model = makeModel(rootA, defaults: defaults)
        model.newRequest()
        model.draftURL = "https://api.test/login"
        HistoryStubURLProtocol.reset(stub(headers: ["Set-Cookie": "sid=abc123; Max-Age=3600; Path=/"]))
        model.send()
        let first = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(first)
        XCTAssertEqual(model.cookieCount, 1)

        // 切到项目 B：jar 清空（B 没有 cookie）
        model.openOrCreateProject(at: rootB)
        XCTAssertEqual(model.cookieCount, 0, "换项目后 jar 换成新项目的（空）")
        XCTAssertTrue(model.cookieJar.cookies().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cookiesFileURL(rootB).path), "新项目不凭空写 cookie 文件")

        // 切回项目 A：jar 从 A 的 cookies.json 载回
        model.openOrCreateProject(at: rootA)
        XCTAssertEqual(model.cookieCount, 1, "切回项目 A：Cookie 恢复")
        XCTAssertEqual(model.cookieJar.cookies(for: "api.test").map(\.nameValue), ["sid=abc123"])
    }

    func testClearCookiesEmptiesJarAndPersistsEmptyFile() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/login"
        HistoryStubURLProtocol.reset(stub(headers: ["Set-Cookie": "sid=abc123; Max-Age=3600; Path=/"]))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(model.cookieCount, 1)

        XCTAssertEqual(model.clearCookies(), 1, "返回清掉的条数")
        XCTAssertEqual(model.cookieCount, 0)
        XCTAssertTrue(model.cookieJar.cookies().isEmpty)
        XCTAssertTrue(model.message?.contains("已清空 1 条 Cookie") ?? false, model.message ?? "nil")
        let loaded = CookieJar()
        loaded.load(from: cookiesFileURL(root))
        XCTAssertEqual(loaded.count, 0, "清空后磁盘文件也空了")
        XCTAssertEqual(model.clearCookies(), 0, "已经空了再清返回 0")
    }

    func testBadCookieFileFallsBackToEmptyJar() throws {
        let root = makeTemporaryDirectory()
        let file = cookiesFileURL(root)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: file)

        let model = makeModel(root)
        XCTAssertEqual(model.cookieCount, 0, "坏 cookies.json → 空 jar，不崩")
        XCTAssertTrue(model.cookieJar.cookies().isEmpty)

        // 之后正常存 cookie 会把坏文件覆盖掉
        model.cookieJar.store(setCookieHeaders: ["sid=abc123; Max-Age=3600; Path=/"], for: URL(string: "https://api.test/")!)
        model.saveCookieJar()
        let loaded = CookieJar()
        loaded.load(from: file)
        XCTAssertEqual(loaded.cookies(for: "api.test").map(\.nameValue), ["sid=abc123"])
    }

    func testNoProjectKeepsCookiesInMemoryOnly() throws {
        let model = AppModel()
        model.cookieDefaults = makeDefaults()
        XCTAssertNil(model.projectURL)
        XCTAssertNil(model.cookieJarFileURL, "没打开项目：jar 没有落盘位置")
        model.cookieJar.store(setCookieHeaders: ["sid=1; Path=/"], for: URL(string: "https://api.test/")!)
        model.saveCookieJar()
        XCTAssertEqual(model.cookieCount, 1, "内存 jar 照常计数")
        XCTAssertEqual(model.cookieJar.cookies().map(\.nameValue), ["sid=1"])
    }

    // MARK: - SSE / Runner 也带 jar

    func testSSESendStoresAndCarriesCookieFromJar() async throws {
        let server = try SSEAppTestServer(script: SSEAppTestServer.Script(
            status: 200,
            headers: ["Content-Type": "text/event-stream", "Set-Cookie": "sse=abc; Path=/"],
            chunks: [Data("data: hi\n\n".utf8)]
        ))
        server.start()
        addTeardownBlock { server.stop() }

        let root = makeTemporaryDirectory()
        let model = AppModel()
        model.cookieDefaults = makeDefaults()
        model.openOrCreateProject(at: root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"

        model.send()
        let closed = await waitUntil { !model.isSending && model.sseStream?.phase == .closed }
        XCTAssertTrue(closed, "SSE 流应正常结束")
        XCTAssertEqual(model.cookieCount, 1, "SSE 响应的 Set-Cookie 存进 jar")
        XCTAssertEqual(model.cookieJar.cookies(for: "127.0.0.1").map(\.nameValue), ["sse=abc"])
        XCTAssertEqual(server.requests.first?.headers["cookie"], nil, "第一次没有 cookie 可带")

        // 第二次 SSE：自动带上 jar 里的 Cookie
        model.send()
        let closedAgain = await waitUntil { !model.isSending && model.sseStream?.phase == .closed && server.requests.count >= 2 }
        XCTAssertTrue(closedAgain)
        XCTAssertEqual(server.requests.last?.headers["cookie"], "sse=abc", "第二次 SSE 请求带上 jar 的 Cookie")
    }

    func testRunnerSharesProjectCookieJarAndSavesAfterRun() async throws {
        let root = makeTemporaryDirectory()
        let request = APIRequest(name: "登录", method: .get, url: "https://api.test/login")
        let collection = CollectionGroup(name: "认证", items: [.request(request)])
        var store = try ProjectStore.createProject(at: root, name: "cookie-runner-tests", initGit: false)
        try store.save(collection: collection)

        let model = AppModel()
        model.urlSessionConfiguration = RunnerStubURLProtocol.makeConfiguration()
        model.networkSettingsProvider = { NetworkSettings() }
        model.cookieDefaults = makeDefaults()
        model.openOrCreateProject(at: root)
        RunnerStubURLProtocol.reset { request in
            if request.url?.path == "/login" {
                return .init(status: 200, headers: ["Set-Cookie": "sid=abc123; Max-Age=3600; Path=/"], body: Data("ok".utf8))
            }
            return .init(status: 200, body: Data("ok".utf8))
        }
        model.selectRunnerCollection(collection.id)
        model.runnerSelectedRequestIDs = [request.id]
        XCTAssertTrue(model.startRunner())
        let finished = await waitUntil { !model.isRunnerRunning && model.runnerReport != nil }
        XCTAssertTrue(finished, "批量运行应结束")
        XCTAssertEqual(model.runnerReport?.stats.passed, 1)

        XCTAssertEqual(model.cookieCount, 1, "批量运行的响应 Set-Cookie 存进项目 jar")
        let loaded = CookieJar()
        loaded.load(from: cookiesFileURL(root))
        XCTAssertEqual(loaded.cookies(for: "api.test").map(\.nameValue), ["sid=abc123"], "运行收尾把 jar 落盘")
    }
}
