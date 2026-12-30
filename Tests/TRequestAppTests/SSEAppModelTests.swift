import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// AppModel 的 SSE 模式：草稿请求模式存取、`send()` 分流、状态机（连接中 / 在线 / 已结束 / 出错 / 已停止）、
/// 停止 / 取消 / 切走取消、清空事件、历史记录与重放。真实本地 socket（`SSEAppTestServer`），不弹窗口、不连外网。
@MainActor
final class SSEAppModelTests: XCTestCase {

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        HistoryStubURLProtocol.reset()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-sse-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    /// SSE 测试用：`urlSessionConfiguration` 保持默认 `.ephemeral`（真实连 127.0.0.1）。
    private func makeModel(_ root: URL) -> AppModel {
        let model = AppModel()
        model.openOrCreateProject(at: root)
        return model
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func startServer(_ script: SSEAppTestServer.Script) throws -> SSEAppTestServer {
        let server = try SSEAppTestServer(script: script)
        server.start()
        addTeardownBlock { server.stop() }
        return server
    }

    private func collectionFileText(_ root: URL) throws -> String {
        let directory = root.appendingPathComponent("collections", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        return try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    // MARK: - 草稿请求模式（保存 / 载入）

    func testDraftRequestModeSavedAndReloadedWithProject() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftName = "事件流"
        model.draftRequestMode = .sse
        model.draftURL = "https://api.test/events"

        model.newRequest()
        model.draftName = "普通"
        model.draftRequestMode = .http
        model.draftURL = "https://api.test/plain"
        model.saveDraft()

        // 回到 SSE 那条
        let sseID = try XCTUnwrap(model.collections.first?.flattenedRequests().first?.request.id)
        model.selectOnly(sseID)
        XCTAssertEqual(model.draftRequestMode, .sse, "载入草稿应恢复请求模式")
        model.saveDraft()

        let text = try collectionFileText(root)
        XCTAssertTrue(text.contains("\"requestMode\""), text)
        XCTAssertTrue(text.contains("\"sse\""), text)

        // 重新打开项目：请求模式从 JSON 恢复
        let reopened = makeModel(root)
        let reloadedID = try XCTUnwrap(reopened.collections.first?.flattenedRequests().first?.request.id)
        reopened.selectOnly(reloadedID)
        XCTAssertEqual(reopened.draftRequestMode, .sse)
        XCTAssertEqual(reopened.draftRequest().requestMode, .sse)
    }

    func testDraftRequestCarriesRequestMode() {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        XCTAssertEqual(model.draftRequest().requestMode, .http)
        model.draftRequestMode = .sse
        XCTAssertEqual(model.draftRequest().requestMode, .sse)
    }

    func testHTTPRequestJSONDoesNotContainRequestMode() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftName = "普通请求"
        model.draftURL = "https://api.test/plain"
        model.saveDraft()
        let text = try collectionFileText(root)
        XCTAssertFalse(text.contains("requestMode"), "HTTP 请求不写 requestMode（旧 JSON 字节不变）：\(text)")
    }

    // MARK: - 正常 SSE 流程

    func testSendSSEConnectsReceivesEventsAndCloses() async throws {
        let server = try startServer(.text([
            "id: 1\nevent: greeting\ndata: hello\n\n",
            "data: 第二条\n\n",
            "event: end\ndata: bye\n\n"
        ]))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"

        XCTAssertNil(model.sseStream, "发之前没有 SSE 状态")
        model.send()
        let finished = await waitUntil { model.sseStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(finished, "SSE 流应正常结束；当前：\(String(describing: model.sseStream?.phase))")

        let state = try XCTUnwrap(model.sseStream)
        XCTAssertEqual(state.phase, .closed)
        XCTAssertEqual(state.statusCode, 200)
        XCTAssertEqual(state.headers["Content-Type"], "text/event-stream")
        XCTAssertEqual(state.finalURL, server.baseURL + "/events")
        XCTAssertEqual(state.events.map(\.data), ["hello", "第二条", "bye"])
        XCTAssertEqual(state.events.map(\.event), ["greeting", "message", "end"])
        XCTAssertEqual(state.events.map(\.id), ["1", "1", "1"])
        XCTAssertEqual(state.totalEventCount, 3)
        XCTAssertEqual(state.droppedEventCount, 0)
        XCTAssertNil(state.errorMessage)
        XCTAssertFalse(state.isActive)
        XCTAssertNotNil(state.durationMs)
        XCTAssertNil(model.responseError, "SSE 不走 responseError（看 sseStream）")
        XCTAssertNil(model.response)
        XCTAssertNil(model.executionResult)

        // 请求头：默认 Accept: text/event-stream
        let sent = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(sent.method, "GET")
        XCTAssertEqual(sent.path, "/events")
        XCTAssertEqual(sent.headers["accept"], "text/event-stream")

        // 历史：记一条 SSE（状态码 / 耗时 / 无响应体预览 / 请求快照带 requestMode）
        XCTAssertEqual(model.historyEntries.count, 1)
        let entry = try XCTUnwrap(model.historyEntries.first)
        XCTAssertEqual(entry.statusCode, 200)
        XCTAssertEqual(entry.request.requestMode, .sse)
        XCTAssertNil(entry.responsePreview, "事件流全文不落历史")
        XCTAssertNil(entry.byteCount)
        XCTAssertNil(entry.errorMessage)
        XCTAssertEqual(entry.finalURL, server.baseURL + "/events")
        XCTAssertEqual(entry.responseContentType, "text/event-stream")
        XCTAssertNotNil(entry.durationMs)
    }

    func testSSEStaysOpenShowsOpenPhaseThenStopKeepsEventsAndSkipsHistory() async throws {
        let server = try startServer(.text(["event: a\ndata: 1\n\n"], holdOpen: true))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"

        model.send()
        let opened = await waitUntil { model.sseStream?.phase == .open && (model.sseStream?.events.count ?? 0) == 1 }
        XCTAssertTrue(opened, "应进入在线状态并收到第一条事件")
        XCTAssertTrue(model.isSending, "SSE 开着时算发送中（发送按钮禁用、取消可用）")
        XCTAssertEqual(model.sseStream?.statusCode, 200)
        XCTAssertEqual(model.sseStream?.events.first?.event, "a")
        XCTAssertEqual(model.sseStream?.events.first?.data, "1")
        XCTAssertNil(model.sseStream?.durationMs, "还在进行中不算耗时")

        model.stopSSE()
        XCTAssertEqual(model.sseStream?.phase, .stopped, "停止立即生效")
        XCTAssertFalse(model.isSending)
        XCTAssertNotNil(model.sseStream?.durationMs)
        XCTAssertEqual(model.sseStream?.events.map(\.data), ["1"], "已收到的事件保留")
        XCTAssertEqual(model.sseStream?.totalEventCount, 1)

        // 停止后不再追加事件、不记历史（取消不记）、连接断开
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.sseStream?.events.count, 1)
        XCTAssertEqual(model.sseStream?.phase, .stopped)
        XCTAssertTrue(model.historyEntries.isEmpty, "用户停止不记历史（与 HTTP 取消不记一致）")
        let disconnected = await waitUntil(timeout: 2.5) { server.clientDisconnectCount >= 1 }
        XCTAssertTrue(disconnected, "停止后应断开连接")
    }

    func testCancelRoutesToStopSSE() async throws {
        let server = try startServer(.text(["data: one\n\n"], holdOpen: true))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"

        model.send()
        let gotOne = await waitUntil { (model.sseStream?.events.count ?? 0) == 1 }
        XCTAssertTrue(gotOne)

        model.cancel() // ⌘. / 菜单「停止 SSE」
        XCTAssertEqual(model.sseStream?.phase, .stopped)
        XCTAssertFalse(model.isSending)
        XCTAssertNil(model.responseError, "停止 SSE 不写「请求已取消」")
        XCTAssertEqual(model.sseStream?.events.map(\.data), ["one"])
        XCTAssertTrue(model.historyEntries.isEmpty)
    }

    func testSendWhileSSEActiveIsIgnored() async throws {
        let server = try startServer(.text(["data: one\n\n"], holdOpen: true))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"

        model.send()
        let gotOne = await waitUntil { (model.sseStream?.events.count ?? 0) == 1 }
        XCTAssertTrue(gotOne)
        model.send() // isSending 期间直接忽略（不并发连第二条流）
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(server.requests.count, 1, "只发出去一次")
        XCTAssertEqual(model.sseStream?.events.count, 1)
        model.stopSSE()
    }

    // MARK: - 非 2xx / 准备失败

    func testSSENon2xxFailsAndRecordsFailureHistory() async throws {
        let server = try startServer(SSEAppTestServer.Script(
            status: 503,
            headers: ["Content-Type": "application/json"],
            chunks: [Data("{\"error\":\"down\"}".utf8)]
        ))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"

        model.send()
        let failed = await waitUntil { model.sseStream?.phase == .failed && !model.isSending }
        XCTAssertTrue(failed, "非 2xx 应进出错状态")

        let state = try XCTUnwrap(model.sseStream)
        XCTAssertEqual(state.phase, .failed)
        XCTAssertNil(state.statusCode, "非 2xx 不算建立连接")
        XCTAssertTrue(state.events.isEmpty)
        let message = try XCTUnwrap(state.errorMessage)
        XCTAssertTrue(message.contains("503"), message)
        XCTAssertTrue(message.contains("down"), "错误体预览带进错误文案：\(message)")
        XCTAssertNil(model.responseError)
        XCTAssertNil(model.response)
        XCTAssertNotNil(state.durationMs)

        XCTAssertEqual(model.historyEntries.count, 1, "连不上也记一条失败历史")
        let entry = try XCTUnwrap(model.historyEntries.first)
        XCTAssertNil(entry.statusCode)
        XCTAssertTrue(entry.errorMessage?.contains("503") ?? false, entry.errorMessage ?? "nil")
        XCTAssertEqual(entry.request.requestMode, .sse)
    }

    func testSSEPrepareFailureSetsFailedAndRecordsHistory() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = "not a valid url"

        model.send()
        let failed = await waitUntil { model.sseStream?.phase == .failed && !model.isSending }
        XCTAssertTrue(failed)
        let message = try XCTUnwrap(model.sseStream?.errorMessage)
        XCTAssertTrue(message.hasPrefix("请求失败"), message)
        XCTAssertNil(model.sseStream?.statusCode)
        XCTAssertEqual(model.historyEntries.count, 1)
        XCTAssertNotNil(model.historyEntries.first?.errorMessage)
    }

    func testSSEPreRequestScriptAbortDoesNotConnect() async throws {
        let server = try startServer(.text(["data: never\n\n"]))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"
        model.draftPreRequestScript = "throw new Error('boom');"

        model.send()
        let failed = await waitUntil { model.sseStream?.phase == .failed && !model.isSending }
        XCTAssertTrue(failed)
        let message = try XCTUnwrap(model.sseStream?.errorMessage)
        XCTAssertTrue(message.contains("前置脚本出错"), message)
        XCTAssertNotNil(model.executionResult?.preRequestError, "脚本错误结果保留给「测试」区展示")
        XCTAssertTrue(server.requests.isEmpty, "前置脚本报错不发请求")
        XCTAssertEqual(model.historyEntries.count, 1)
    }

    // MARK: - 切走 / 新发送 / 清空

    func testSwitchingSelectionAbortsActiveSSEAndDropsState() async throws {
        let server = try startServer(.text(["data: one\n\n"], holdOpen: true))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"
        model.saveDraft()
        let sseID = model.draftID

        model.newRequest()
        model.draftURL = "https://api.test/other"
        model.saveDraft()
        let otherID = model.draftID

        model.selectOnly(sseID)
        XCTAssertEqual(model.draftRequestMode, .sse)
        model.send()
        let gotOne = await waitUntil { (model.sseStream?.events.count ?? 0) == 1 }
        XCTAssertTrue(gotOne)

        model.selectOnly(otherID)
        XCTAssertNil(model.sseStream, "切走即清掉 SSE 状态（不落到新选中的请求上）")
        XCTAssertFalse(model.isSending)
        XCTAssertNil(model.response)
        XCTAssertNil(model.responseError)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(model.sseStream)
        XCTAssertTrue(model.historyEntries.isEmpty, "被切走取消的 SSE 不记历史")
        let disconnected = await waitUntil(timeout: 2.5) { server.clientDisconnectCount >= 1 }
        XCTAssertTrue(disconnected, "切走后应断开 SSE 连接")
        XCTAssertEqual(model.draftID, otherID)
    }

    func testStartingHTTPSendClearsPreviousSSEState() async throws {
        let server = try startServer(.text(["data: gone\n\n"]))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"
        model.saveDraft()
        model.send()
        let closed = await waitUntil { model.sseStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(closed)
        XCTAssertNotNil(model.sseStream)

        // 切回 HTTP 模式发普通请求：SSE 状态清掉，响应区回到普通响应
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("plain".utf8)))
        model.draftRequestMode = .http
        model.draftURL = "https://api.test/plain"
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertNil(model.sseStream, "普通 HTTP 发送清掉 SSE 状态")
        XCTAssertEqual(model.response?.statusCode, 200)
        XCTAssertEqual(model.historyEntries.count, 2, "SSE 一条 + HTTP 一条")
    }

    func testClearSSEEventsResetsListAndCounters() async throws {
        let server = try startServer(.text(["data: a\n\n", "data: b\n\n"]))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"
        model.send()
        let closed = await waitUntil { model.sseStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(closed)
        XCTAssertEqual(model.sseStream?.totalEventCount, 2)

        model.clearSSEEvents()
        XCTAssertEqual(model.sseStream?.events, [])
        XCTAssertEqual(model.sseStream?.totalEventCount, 0)
        XCTAssertEqual(model.sseStream?.droppedEventCount, 0)
        XCTAssertEqual(model.sseStream?.phase, .closed, "清空事件不动连接状态")
        XCTAssertEqual(model.historyEntries.count, 1, "清空事件不影响历史")
    }

    // MARK: - SSE 不带请求体 / 脚本 / 事件保留上限

    func testSSEDoesNotSendRequestBodyButKeepsItInDraft() async throws {
        let server = try startServer(.text(["data: ok\n\n"]))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftBodyKind = .json
        model.draftBodyText = "{\"x\":1}"
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"

        model.send()
        let closed = await waitUntil { model.sseStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(closed)

        let sent = try XCTUnwrap(server.requests.first)
        XCTAssertTrue(sent.body.isEmpty, "SSE 请求不发送请求体")
        XCTAssertNil(sent.headers["content-type"], "没有请求体就不补 Content-Type")

        // 切回 HTTP：草稿里的请求体还在（没有丢数据）
        model.draftRequestMode = .http
        XCTAssertEqual(model.draftBodyKind, .json)
        XCTAssertEqual(model.draftBodyText, "{\"x\":1}")
        if case .raw(let text, let contentType) = model.draftRequest().body {
            XCTAssertEqual(text, "{\"x\":1}")
            XCTAssertEqual(contentType, RequestBody.jsonContentType)
        } else {
            XCTFail("切回 HTTP 后请求体应还原为 JSON")
        }
    }

    func testSSEPreRequestScriptSetsHeader() async throws {
        let server = try startServer(.text(["data: ok\n\n"]))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"
        model.draftPreRequestScript = "request.setHeader('X-From-Script', 'yes');"

        model.send()
        let closed = await waitUntil { model.sseStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(closed)
        let sent = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(sent.headers["x-from-script"], "yes", "前置脚本照样执行（与 HTTP 共用 RequestExecution.prepare）")
    }

    func testModelRetainsAtMostMaxEvents() async throws {
        let payload = (0..<505).map { "data: \($0)\n\n" }.joined()
        let server = try startServer(.text([payload]))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"

        model.send()
        let closed = await waitUntil(timeout: 8) { model.sseStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(closed)

        let state = try XCTUnwrap(model.sseStream)
        XCTAssertEqual(state.totalEventCount, 505, "计数包含被挤掉的")
        XCTAssertEqual(state.events.count, SSEModelLimits.maxRetainedEvents, "界面只保留最近 \(SSEModelLimits.maxRetainedEvents) 条")
        XCTAssertEqual(state.droppedEventCount, 505 - SSEModelLimits.maxRetainedEvents)
        XCTAssertEqual(state.events.first?.data, "5", "保留的是最新的 500 条")
        XCTAssertEqual(state.events.last?.data, "504")
    }

    // MARK: - 历史重放

    func testReplaySSEHistoryEntryStartsNewStream() async throws {
        let server = try startServer(.text(["event: e\ndata: 1\n\n"]))
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        model.draftURL = server.baseURL + "/events"
        model.saveDraft()

        model.send()
        let firstClosed = await waitUntil { model.sseStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(firstClosed)
        XCTAssertEqual(model.historyEntries.count, 1)

        let entryID = try XCTUnwrap(model.historyEntries.first?.id)
        XCTAssertTrue(model.replayHistoryEntry(id: entryID))
        XCTAssertNotNil(model.sseStream, "重放 SSE 历史走 SSE（重新开流）")
        let replayed = await waitUntil { model.sseStream?.phase == .closed && !model.isSending && model.historyEntries.count == 2 }
        XCTAssertTrue(replayed, "重放后流结束并再记一条历史")
        XCTAssertEqual(model.sseStream?.events.map(\.data), ["1"])
        XCTAssertEqual(model.historyEntries.first?.request.requestMode, .sse)
        XCTAssertEqual(server.requests.count, 2)
        XCTAssertEqual(model.draftURL, server.baseURL + "/events", "重放不改当前草稿")
        XCTAssertEqual(model.draftRequestMode, .sse)
    }
}
