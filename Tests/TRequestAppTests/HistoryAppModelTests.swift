import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// 挂在 AppModel 注入的 `URLSessionConfiguration` 上的 stub：不绑真实 socket，不弹窗。
final class HistoryStubURLProtocol: URLProtocol {
    struct Stub {
        var statusCode: Int = 200
        var headers: [String: String] = ["Content-Type": "application/json"]
        var body: Data = Data("{\"ok\":true}".utf8)
        var delay: TimeInterval = 0
        var error: Error?
    }

    private static let lock = NSLock()
    private static var storedStub = Stub()
    private static var storedRequests: [URLRequest] = []

    private let stateLock = NSLock()
    private var stopped = false

    static func reset(_ stub: Stub = Stub()) {
        lock.lock()
        storedStub = stub
        storedRequests = []
        lock.unlock()
    }

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return storedRequests
    }

    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HistoryStubURLProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let stub = HistoryStubURLProtocol.storedStub
        HistoryStubURLProtocol.lock.lock()
        HistoryStubURLProtocol.storedRequests.append(request)
        HistoryStubURLProtocol.lock.unlock()

        if let error = stub.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }

        let deliver: () -> Void = { [weak self] in
            guard let self, !self.isStopped else { return }
            guard let url = self.request.url,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: stub.statusCode,
                      httpVersion: "HTTP/1.1",
                      headerFields: stub.headers
                  ) else { return }
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !stub.body.isEmpty {
                self.client?.urlProtocol(self, didLoad: stub.body)
            }
            self.client?.urlProtocolDidFinishLoading(self)
        }

        if stub.delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + stub.delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        stateLock.lock()
        stopped = true
        stateLock.unlock()
    }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }
}

/// AppModel 的请求历史：发送成功 / 失败 / 取消的记录、快照时机、重放、载入到编辑器、删除清空、
/// 历史写失败不打断发送、重新打开项目恢复历史。全部在临时目录里跑，不弹窗口、不连真实网络。
@MainActor
final class HistoryAppModelTests: XCTestCase {

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        HistoryStubURLProtocol.reset()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-history-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func historyFile(_ root: URL) -> URL {
        root.appendingPathComponent(".trequest/history/history.json")
    }

    private func makeModel(_ root: URL) -> AppModel {
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        model.openOrCreateProject(at: root)
        return model
    }

    /// 轮询等待条件成立（默认 3 秒）。
    private func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    // MARK: - 发送成功 / 失败 / 取消的记录

    func testSendSuccessRecordsHistoryWithSummaryAndPreview() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let envID = try XCTUnwrap(model.addEnvironment(named: "QA"))
        model.setEnvironmentVariables(id: envID, [KeyValueItem(key: "host", value: "https://api.test")])
        model.selectEnvironment(envID)
        model.draftName = "列用户"
        model.draftMethod = .post
        model.draftURL = "{{host}}/users"
        model.draftHeaders = [KeyValueItem(key: "X-Trace", value: "t-1")]
        model.draftBodyKind = .json
        model.draftBodyText = "{\"name\":\"alice\"}"

        let payload = Data("{\"id\":7,\"name\":\"alice\"}".utf8)
        HistoryStubURLProtocol.reset(.init(statusCode: 201, headers: ["Content-Type": "application/json"], body: payload))

        XCTAssertTrue(model.historyEntries.isEmpty, "发送前没有历史")
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "请求应该结束")

        XCTAssertEqual(model.response?.statusCode, 201)
        XCTAssertNil(model.responseError)
        XCTAssertEqual(model.historyEntries.count, 1)

        let entry = try XCTUnwrap(model.historyEntries.first)
        XCTAssertEqual(entry.method, .post)
        XCTAssertEqual(entry.url, "{{host}}/users", "原 URL 快照保留占位符")
        XCTAssertEqual(entry.finalURL, "https://api.test/users", "最终 URL 是变量解析后的")
        XCTAssertEqual(entry.request.name, "列用户")
        XCTAssertEqual(entry.request.headers.map(\.key), ["X-Trace"])
        XCTAssertEqual(entry.request.body, .raw(text: "{\"name\":\"alice\"}", contentType: "application/json"))
        XCTAssertEqual(entry.environmentID, envID)
        XCTAssertEqual(entry.environmentName, "QA")
        XCTAssertEqual(entry.statusCode, 201)
        XCTAssertEqual(entry.byteCount, payload.count)
        XCTAssertNotNil(entry.durationMs)
        XCTAssertNil(entry.errorMessage)
        XCTAssertEqual(entry.responsePreview, "{\"id\":7,\"name\":\"alice\"}")
        XCTAssertEqual(entry.responseContentType, "application/json")

        // 落盘：.trequest/history/history.json
        XCTAssertTrue(FileManager.default.fileExists(atPath: historyFile(root).path))
        let store = RequestHistoryStore(projectRootURL: root)
        XCTAssertEqual(store.load().map(\.id), [entry.id])
    }

    func testHistoryRecordsSnapshotAtSendTimeNotLaterDraftEdits() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/at-send-time"

        HistoryStubURLProtocol.reset(.init(statusCode: 200, delay: 0.15))
        model.send()
        // 发送还在路上时改草稿：历史里应该是发送那一刻的快照
        model.draftURL = "https://api.test/edited-later"
        model.draftName = "改名之后"
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)

        let entry = try XCTUnwrap(model.historyEntries.first)
        XCTAssertEqual(entry.request.url, "https://api.test/at-send-time")
        XCTAssertEqual(entry.request.name, "新请求")
    }

    func testSendFailureRecordsHistoryWithErrorMessage() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/down"

        HistoryStubURLProtocol.reset(.init(error: URLError(.cannotConnectToHost)))
        model.send()
        let finished = await waitUntil { !model.isSending && model.responseError != nil }
        XCTAssertTrue(finished, "失败也应该结束发送状态")

        XCTAssertNotNil(model.responseError)
        XCTAssertNil(model.response)
        XCTAssertEqual(model.historyEntries.count, 1)
        let entry = try XCTUnwrap(model.historyEntries.first)
        XCTAssertNil(entry.statusCode)
        XCTAssertNil(entry.responsePreview)
        XCTAssertEqual(entry.request.url, "https://api.test/down")
        XCTAssertEqual(entry.finalURL, "https://api.test/down", "失败也记下解析后的最终 URL")
        XCTAssertNotNil(entry.durationMs, "失败耗时用墙钟计时")
        XCTAssertTrue(entry.errorMessage?.contains("请求失败") ?? false, "errorMessage: \(entry.errorMessage ?? "nil")")
        XCTAssertTrue(entry.isFailure)
        XCTAssertEqual(RequestHistoryStore(projectRootURL: root).load().count, 1, "失败记录也落盘")
    }

    func testPrepareFailureRecordsHistoryWithoutNetwork() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "http://[bad"
        HistoryStubURLProtocol.reset()
        model.send()
        // 准备阶段在后台线程跑（Q10）：等它失败回来，不发网络请求
        let failed = await waitUntil { !model.isSending && model.responseError != nil }
        XCTAssertTrue(failed, "准备失败应结束发送状态")
        XCTAssertNotNil(model.responseError)
        XCTAssertFalse(model.isSending)
        XCTAssertTrue(HistoryStubURLProtocol.requests.isEmpty)
        XCTAssertEqual(model.historyEntries.count, 1)
        let entry = try XCTUnwrap(model.historyEntries.first)
        XCTAssertNil(entry.statusCode)
        XCTAssertNil(entry.finalURL)
        XCTAssertTrue(entry.errorMessage?.contains("请求失败") ?? false)
    }

    func testCancelDoesNotRecordHistory() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        HistoryStubURLProtocol.reset(.init(statusCode: 200, delay: 0.6))
        model.send()
        try? await Task.sleep(nanoseconds: 80_000_000)
        model.cancel()
        XCTAssertFalse(model.isSending)
        let cancelled = await waitUntil { model.responseError == "请求已取消" }
        XCTAssertTrue(cancelled, "取消后显示「请求已取消」")
        // 给被取消的 Task 一点时间收尾
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertTrue(model.historyEntries.isEmpty, "取消不记历史")
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyFile(root).path))
    }

    // MARK: - 持久化

    func testHistorySurvivesReopen() async throws {
        let root = makeTemporaryDirectory()
        let first = makeModel(root)
        first.newRequest()
        first.draftURL = "https://api.test/persisted"
        HistoryStubURLProtocol.reset(.init(statusCode: 200))
        first.send()
        let finished = await waitUntil { !first.isSending && first.response != nil }
        XCTAssertTrue(finished)
        let recordedID = try XCTUnwrap(first.historyEntries.first?.id)

        let reopened = makeModel(root)
        XCTAssertEqual(reopened.historyEntries.map(\.id), [recordedID], "重新打开项目恢复历史")
        XCTAssertEqual(reopened.historyEntries.first?.request.url, "https://api.test/persisted")

        // 换一个项目：历史跟着换（不是全局共享的）
        let otherRoot = makeTemporaryDirectory()
        let other = makeModel(otherRoot)
        XCTAssertTrue(other.historyEntries.isEmpty)
    }

    // MARK: - 重放

    func testReplayUsesCurrentEnvironmentAndRecordsNewHistory() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let envID = try XCTUnwrap(model.addEnvironment(named: "QA"))
        model.setEnvironmentVariables(id: envID, [KeyValueItem(key: "host", value: "https://one.test")])
        model.selectEnvironment(envID)
        model.draftURL = "{{host}}/replay"

        HistoryStubURLProtocol.reset(.init(statusCode: 200, body: Data("first".utf8)))
        model.send()
        var finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        let original = try XCTUnwrap(model.historyEntries.first)
        XCTAssertEqual(original.finalURL, "https://one.test/replay")

        // 改环境变量 + 改当前草稿，再重放原记录
        model.setEnvironmentVariables(id: envID, [KeyValueItem(key: "host", value: "https://two.test")])
        model.flushEnvironmentSaves()
        model.draftURL = "https://api.test/current-draft"
        HistoryStubURLProtocol.reset(.init(statusCode: 202, body: Data("second".utf8)))

        XCTAssertTrue(model.replayHistoryEntry(id: original.id))
        finished = await waitUntil { !model.isSending && model.response?.statusCode == 202 }
        XCTAssertTrue(finished, "重放应该拿到新响应")

        XCTAssertEqual(model.historyEntries.count, 2, "重放照常记一条新历史")
        let replayed = try XCTUnwrap(model.historyEntries.first)
        XCTAssertNotEqual(replayed.id, original.id)
        XCTAssertEqual(replayed.finalURL, "https://two.test/replay", "重放用当前环境重新解析变量")
        XCTAssertEqual(replayed.request.url, "{{host}}/replay", "快照本身还是原请求")
        XCTAssertEqual(replayed.statusCode, 202)
        XCTAssertEqual(replayed.responsePreview, "second")
        XCTAssertEqual(model.response?.statusCode, 202, "结果写进主窗口响应区")
        XCTAssertEqual(model.draftURL, "https://api.test/current-draft", "重放不改动当前草稿")
        // 实际发出的请求 URL 是当前环境解析后的
        XCTAssertEqual(HistoryStubURLProtocol.requests.last?.url?.absoluteString, "https://two.test/replay")

        // 找不到的记录 / 发送中 不会重放
        XCTAssertFalse(model.replayHistoryEntry(id: UUID()))
    }

    // MARK: - 载入到编辑器

    func testLoadHistoryEntryIntoEditorCreatesNewRequestAndSelectsIt() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftName = "原始请求"
        model.draftMethod = .put
        model.draftURL = "https://api.test/items/1"
        model.draftHeaders = [KeyValueItem(key: "X-A", value: "1")]
        model.draftBodyKind = .json
        model.draftBodyText = "{\"k\":1}"
        HistoryStubURLProtocol.reset(.init(statusCode: 200))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        let entry = try XCTUnwrap(model.historyEntries.first)

        // 改掉当前草稿（模拟用户正在编辑别的内容）
        model.draftURL = "https://api.test/something-else"
        model.draftBodyText = "{\"k\":2}"

        let newID = try XCTUnwrap(model.loadHistoryEntryIntoEditor(id: entry.id))
        XCTAssertNotEqual(newID, entry.request.id, "载入是新请求，不复用旧 id")
        XCTAssertEqual(model.draftID, newID, "载入后编辑器切到新请求")
        XCTAssertTrue(model.draftIsPersisted)
        XCTAssertEqual(model.draftName, "原始请求 2", "重名自动加编号")
        XCTAssertEqual(model.draftMethod, .put)
        XCTAssertEqual(model.draftURL, "https://api.test/items/1")
        XCTAssertEqual(model.draftHeaders.map(\.key), ["X-A"])
        XCTAssertEqual(model.draftBodyKind, .json)
        XCTAssertEqual(model.draftBodyText, "{\"k\":1}")

        // 新请求写进了当前集合（和原请求同一个集合）
        let allRequests = model.sidebarSections.flatMap(\.requests)
        XCTAssertEqual(allRequests.count, 2)
        XCTAssertTrue(allRequests.contains { $0.id == newID })
        let reopened = makeModel(root)
        XCTAssertEqual(reopened.sidebarSections.flatMap(\.requests).map(\.name), ["原始请求", "原始请求 2"], "新请求已落盘")

        // 可 ⌘Z 撤销：新请求从集合里移除
        model.undo()
        XCTAssertEqual(model.sidebarSections.flatMap(\.requests).map(\.name), ["原始请求"])

        XCTAssertNil(model.loadHistoryEntryIntoEditor(id: UUID()), "找不到记录返回 nil")
    }

    func testLoadHistoryIntoEditorWithEmptyExistingCollection() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        HistoryStubURLProtocol.reset(.init(statusCode: 200))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        let entry = try XCTUnwrap(model.historyEntries.first)

        // 删掉集合里的请求后集合空了（仍存在，无主选中）；再载入应该进这个集合
        model.deleteRequests(ids: [entry.request.id])
        let newID = try XCTUnwrap(model.loadHistoryEntryIntoEditor(id: entry.id))
        XCTAssertEqual(model.sidebarSections.count, 1, "不新建多余集合")
        XCTAssertEqual(model.sidebarSections.flatMap(\.requests).map(\.id), [newID])
    }

    // MARK: - 删除 / 清空

    func testDeleteAndClearHistoryUpdateMemoryAndDisk() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        HistoryStubURLProtocol.reset(.init(statusCode: 200))
        for url in ["https://api.test/one", "https://api.test/two"] {
            model.draftURL = url
            model.send()
            let finished = await waitUntil { !model.isSending && model.response != nil }
            XCTAssertTrue(finished)
            model.response = nil
        }
        XCTAssertEqual(model.historyEntries.count, 2)
        let newest = try XCTUnwrap(model.historyEntries.first)
        let oldest = try XCTUnwrap(model.historyEntries.last)

        XCTAssertTrue(model.deleteHistoryEntry(id: newest.id))
        XCTAssertEqual(model.historyEntries.map(\.id), [oldest.id])
        XCTAssertEqual(RequestHistoryStore(projectRootURL: root).load().map(\.id), [oldest.id])
        XCTAssertFalse(model.deleteHistoryEntry(id: newest.id), "已经删掉的不再返回成功")

        XCTAssertTrue(model.clearHistory())
        XCTAssertTrue(model.historyEntries.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: historyFile(root).path), "清空删掉历史文件")
        XCTAssertEqual(RequestHistoryStore(projectRootURL: root).load(), [])
    }

    // MARK: - 历史写失败不打断发送

    func testHistoryWriteFailureDoesNotBreakSend() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        // 把 .trequest/history 目录占成一个普通文件：历史目录建不出来，写入必然失败
        let historyDir = root.appendingPathComponent(".trequest/history")
        try FileManager.default.removeItem(at: historyDir)
        try Data("not a directory".utf8).write(to: historyDir)
        HistoryStubURLProtocol.reset(.init(statusCode: 200, body: Data("ok".utf8)))

        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "历史写失败不影响发送流程")
        XCTAssertEqual(model.response?.statusCode, 200)
        XCTAssertNil(model.responseError)
        XCTAssertTrue(model.historyEntries.isEmpty, "写失败时内存不假装写成功")
        XCTAssertTrue(model.message?.contains("历史记录写入失败") ?? false, "message: \(model.message ?? "nil")")
    }

    // MARK: - 显示格式化（纯逻辑）

    func testHistoryFormattingHelpers() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 17, minute: 23))!
        let today = calendar.date(from: DateComponents(year: 2026, month: 12, day: 30, hour: 9, minute: 5, second: 7))!
        let yesterday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 29, hour: 22, minute: 40))!
        let earlierThisYear = calendar.date(from: DateComponents(year: 2026, month: 3, day: 4, hour: 8, minute: 1))!
        let lastYear = calendar.date(from: DateComponents(year: 2025, month: 7, day: 1, hour: 12, minute: 30))!

        XCTAssertEqual(HistoryFormatting.timeText(today, now: now, calendar: calendar), "09:05:07")
        XCTAssertEqual(HistoryFormatting.timeText(yesterday, now: now, calendar: calendar), "昨天 22:40")
        XCTAssertEqual(HistoryFormatting.timeText(earlierThisYear, now: now, calendar: calendar), "3月4日 08:01")
        XCTAssertEqual(HistoryFormatting.timeText(lastYear, now: now, calendar: calendar), "2025年7月1日 12:30")
        XCTAssertEqual(HistoryFormatting.fullTimeText(today, calendar: calendar), "2026年12月30日 09:05:07")

        XCTAssertEqual(HistoryFormatting.byteText(512), "512 B")
        XCTAssertEqual(HistoryFormatting.byteText(2048), "2.0 KB")
        XCTAssertEqual(HistoryFormatting.byteText(1_572_864), "1.50 MB")

        let emptyBody = HistoryFormatting.requestBodyInfo(.none)
        XCTAssertEqual(emptyBody.kindLabel, "none")
        XCTAssertNil(emptyBody.text)

        let raw = HistoryFormatting.requestBodyInfo(.raw(text: "{\"a\":1}", contentType: "application/json"))
        XCTAssertEqual(raw.text, "{\"a\":1}")
        XCTAssertTrue(raw.kindLabel.contains("application/json"))

        let form = HistoryFormatting.requestBodyInfo(.formUrlEncoded([
            KeyValueItem(key: "a", value: "1"),
            KeyValueItem(key: "off", value: "2", enabled: false)
        ]))
        XCTAssertEqual(form.text, "a = 1", "只显示启用的表单字段")

        let multipart = HistoryFormatting.requestBodyInfo(.multipart([
            .text(name: "field", value: "v"),
            .file(name: "avatar", path: "/tmp/a.png", contentType: "image/png")
        ]))
        XCTAssertEqual(multipart.kindLabel, "multipart")
        XCTAssertEqual(multipart.text, "field = v\navatar = @/tmp/a.png · image/png")

        let binary = HistoryFormatting.requestBodyInfo(.binary(base64: "AAAA"))
        XCTAssertNil(binary.text)
        XCTAssertTrue(binary.kindLabel.contains("binary"))
    }

    // MARK: - 历史快照瘦身：重放拦截 / 载入预览

    func testReplayIsBlockedWhenBodySnapshotIsTruncated() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let bigBody = String(repeating: "x", count: 20_000)
        let request = APIRequest(name: "大请求", method: .post, url: "https://api.test/big",
                                 body: .raw(text: bigBody, contentType: "text/plain"))
        let entry = RequestHistoryEntry(request: request, statusCode: 200)
        XCTAssertTrue(entry.isRequestBodyTruncated)
        XCTAssertTrue(model.appendHistory(entry))

        HistoryStubURLProtocol.reset(.init(statusCode: 200, body: Data("ok".utf8)))
        XCTAssertFalse(model.replayHistoryEntry(id: entry.id), "截断的请求体不允许直接重放（不悄悄发预览）")
        XCTAssertTrue(HistoryStubURLProtocol.requests.isEmpty, "不应发出任何请求")
        XCTAssertTrue(model.message?.contains("无法直接重发") ?? false, "message: \(model.message ?? "nil")")

        // history.json 小、不含完整 body
        let text = try String(contentsOf: historyFile(root), encoding: .utf8)
        XCTAssertFalse(text.contains(String(repeating: "x", count: 5000)))

        // 载入到编辑器仍可用：只带 4 KB 预览，并提示快照不完整
        let newID = try XCTUnwrap(model.loadHistoryEntryIntoEditor(id: entry.id))
        XCTAssertNotNil(newID)
        XCTAssertEqual(model.draftBodyKind, .text)
        XCTAssertEqual(model.draftBodyText.utf8.count, 4096)
        XCTAssertTrue(model.message?.contains("请求体快照不完整") ?? false, "message: \(model.message ?? "nil")")
    }

    func testBinaryHistoryEntryStripsBase64AndReplayIsBlocked() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let data = Data((0..<6000).map { UInt8(($0 &* 7 &+ 3) & 0xFF) })
        let request = APIRequest(name: "二进制请求", method: .post, url: "https://api.test/bin",
                                 body: .binary(data: data))
        let entry = RequestHistoryEntry(request: request, statusCode: 200)
        XCTAssertTrue(entry.isRequestBodyTruncated)
        XCTAssertEqual(entry.requestBodyInfo?.binaryStripped, true)
        XCTAssertTrue(model.appendHistory(entry))

        let text = try String(contentsOf: historyFile(root), encoding: .utf8)
        XCTAssertFalse(text.contains(String(data.base64EncodedString().prefix(32))), "history.json 不含 base64 数据")

        let reopened = makeModel(root)
        let loaded = try XCTUnwrap(reopened.historyEntries.first)
        XCTAssertTrue(loaded.isRequestBodyTruncated)
        XCTAssertEqual(loaded.requestBodyInfo?.bodyByteCount, data.count)
        XCTAssertEqual(loaded.requestBodyInfo?.binarySHA256, BinaryBodyStorage.sha256Hex(data))

        HistoryStubURLProtocol.reset()
        XCTAssertFalse(reopened.replayHistoryEntry(id: loaded.id), "二进制快照没数据，不能直接重放")
        XCTAssertTrue(HistoryStubURLProtocol.requests.isEmpty)
        XCTAssertTrue(reopened.message?.contains("二进制请求体") ?? false, "message: \(reopened.message ?? "nil")")
    }
}
