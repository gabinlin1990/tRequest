import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// AppModel 的 WebSocket 模式：编辑模式四选（HTTP / SSE / GraphQL / WebSocket）与草稿保留、
/// 发送分流 `startWebSocket`、状态机（连接中 / 在线 / 已断开 / 失败 / 已停止）、消息时间线保留上限与丢弃计数、
/// 发送文本（256 KB 上限的内联错误）、ping 延迟、断开 / 停止 / 清空、切走取消与历史。
/// 会话用 `FakeWebSocketSession`（不连网、确定性），不弹窗口。
@MainActor
final class WebSocketAppModelTests: XCTestCase {

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        HistoryStubURLProtocol.reset()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-ws-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeModel(_ root: URL) -> AppModel {
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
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

    /// 注入 fake 会话：连接器被调用时把参数记进 `record`。
    private func attachFake(
        _ model: AppModel,
        _ fake: FakeWebSocketSession,
        record: WebSocketConnectRecord? = nil
    ) {
        model.webSocketConnector = { preparation, timeout, jar in
            record?.calls += 1
            record?.preparation = preparation
            record?.timeout = timeout
            record?.cookieJar = jar
            return fake
        }
    }

    /// 新建一条 WebSocket 草稿并 `send()`，等后台准备完成、会话建好（还在「连接中」，握手没回）。
    private func startConnecting(
        _ model: AppModel,
        _ fake: FakeWebSocketSession,
        record: WebSocketConnectRecord? = nil,
        url: String = "ws://127.0.0.1:8080/echo"
    ) async -> Bool {
        model.newRequest()
        model.draftRequestMode = .websocket
        model.draftURL = url
        attachFake(model, fake, record: record)
        model.send()
        return await waitUntil { model.wsSession === fake && model.wsStream?.phase == .connecting }
    }

    /// 已连上（`.connected` 已处理，相位 `.open`）。
    private func startOpen(
        _ model: AppModel,
        _ fake: FakeWebSocketSession,
        record: WebSocketConnectRecord? = nil,
        url: String = "ws://127.0.0.1:8080/echo"
    ) async -> Bool {
        guard await startConnecting(model, fake, record: record, url: url) else { return false }
        fake.emit(.connected(protocolName: nil))
        return await waitUntil { model.wsStream?.phase == .open }
    }

    // MARK: - 模式 resolve / 草稿

    func testEditorModeResolveIncludesWebSocketAndIsMutuallyExclusiveWithGraphQL() {
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: false, requestMode: .http), .http)
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: false, requestMode: .sse), .sse)
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: false, requestMode: .websocket), .websocket)
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: true, requestMode: .http), .graphql)
        // GraphQL 优先于 requestMode（手改出来的 websocket + graphQL 也算 GraphQL 模式）
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: true, requestMode: .websocket), .graphql)
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: true, requestMode: .sse), .graphql)

        let ws = RequestEditorMode.fields(for: .websocket)
        XCTAssertEqual(ws.requestMode, .websocket)
        XCTAssertFalse(ws.graphQLEnabled, "WebSocket 模式 graphQL 归 nil")
        XCTAssertEqual(RequestEditorMode.fields(for: .graphql).requestMode, .http)
        XCTAssertTrue(RequestEditorMode.fields(for: .graphql).graphQLEnabled)
        XCTAssertEqual(RequestEditorMode.allCases.map(\.displayName), ["HTTP", "SSE", "GraphQL", "WebSocket"])
    }

    func testSwitchingModesKeepsDraftBuffersAndCarriesWebSocketMode() {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "ws://127.0.0.1:8080/socket"
        model.draftBodyKind = .json
        model.draftBodyText = "{\"a\":1}"
        model.draftGraphQLQuery = "query { me { id } }"

        let ws = RequestEditorMode.fields(for: .websocket)
        model.draftRequestMode = ws.requestMode
        model.draftGraphQLEnabled = ws.graphQLEnabled
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: model.draftGraphQLEnabled, requestMode: model.draftRequestMode), .websocket)
        XCTAssertEqual(model.draftRequest().requestMode, .websocket)
        XCTAssertNil(model.draftRequest().graphQL)

        // 切到 GraphQL：requestMode 归 .http、graphQL 带上；WebSocket 地址与请求体草稿都还在
        let gql = RequestEditorMode.fields(for: .graphql)
        model.draftRequestMode = gql.requestMode
        model.draftGraphQLEnabled = gql.graphQLEnabled
        XCTAssertEqual(model.draftRequest().requestMode, .http)
        XCTAssertEqual(model.draftRequest().graphQL?.query, "query { me { id } }")
        XCTAssertEqual(model.draftURL, "ws://127.0.0.1:8080/socket")
        XCTAssertEqual(model.draftBodyText, "{\"a\":1}")

        // 切回 WebSocket：graphQL 归 nil，地址 / 请求体草稿不丢
        model.draftRequestMode = ws.requestMode
        model.draftGraphQLEnabled = ws.graphQLEnabled
        XCTAssertNil(model.draftRequest().graphQL)
        XCTAssertEqual(model.draftRequest().requestMode, .websocket)
        XCTAssertEqual(model.draftBodyKind, .json)
        XCTAssertEqual(model.draftBodyText, "{\"a\":1}")
    }

    func testDraftWebSocketModeSavedAndReloadedWithProject() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftName = "socket"
        model.draftRequestMode = .websocket
        model.draftURL = "ws://127.0.0.1:9000/ws"
        model.saveDraft()

        let text = try collectionFileText(root)
        XCTAssertTrue(text.contains("\"requestMode\""), text)
        XCTAssertTrue(text.contains("\"websocket\""), text)

        let reopened = makeModel(root)
        let id = try XCTUnwrap(reopened.collections.first?.flattenedRequests().first?.request.id)
        reopened.selectOnly(id)
        XCTAssertEqual(reopened.draftRequestMode, .websocket)
        XCTAssertEqual(reopened.draftRequest().requestMode, .websocket)
        XCTAssertFalse(reopened.draftGraphQLEnabled)
        XCTAssertEqual(reopened.draftURL, "ws://127.0.0.1:9000/ws")
    }

    // MARK: - dispatchSend 分流 / 前置步骤

    func testDispatchSendRoutesWebSocketToStartWebSocket() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let record = WebSocketConnectRecord()

        XCTAssertNil(model.wsStream, "发之前没有 WS 状态")
        let connected = await startConnecting(model, fake, record: record)
        XCTAssertTrue(connected, "WebSocket 模式应走 startWebSocket，建好会话并停在连接中")
        XCTAssertEqual(record.calls, 1)
        XCTAssertEqual(model.wsStream?.phase, .connecting)
        XCTAssertEqual(model.wsStream?.url, "ws://127.0.0.1:8080/echo")
        XCTAssertTrue(model.isSending, "连接中算发送中（按钮禁用 / 取消可用）")
        XCTAssertNil(model.response)
        XCTAssertNil(model.responseError)
        XCTAssertNil(model.sseStream, "WS 不走 SSE")

        // 传给 connect 的准备结果：握手固定 GET、无请求体、地址解析过变量
        let preparation = try XCTUnwrap(record.preparation)
        XCTAssertEqual(preparation.method, .get)
        XCTAssertEqual(preparation.url.absoluteString, "ws://127.0.0.1:8080/echo")
        XCTAssertNil(preparation.body)
        XCTAssertNotNil(record.cookieJar, "Cookie Jar 开着时传给 WebSocketClient.connect")
        let storedTimeout = UserDefaults.standard.double(forKey: "requestTimeoutSeconds")
        let expectedTimeout: TimeInterval = storedTimeout > 0 ? storedTimeout : 60
        XCTAssertEqual(record.timeout ?? 0, expectedTimeout, accuracy: 0.001, "握手超时用全局超时（默认 60 秒）")
    }

    func testWebSocketHandshakeUsesQueryHeadersAndPreRequestScript() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let record = WebSocketConnectRecord()

        model.newRequest()
        model.draftRequestMode = .websocket
        model.draftURL = "ws://127.0.0.1:8080/echo?room=abc"
        model.draftQueryItems = [KeyValueItem(key: "token", value: "abc", enabled: true)]
        model.draftHeaders = [KeyValueItem(key: "X-Custom", value: "v1", enabled: true)]
        model.draftPreRequestScript = "request.setHeader('X-From-Script', 'yes');\nrequest.setQuery('fromScript', '1');"
        attachFake(model, fake, record: record)
        model.send()
        let connected = await waitUntil { model.wsSession === fake }
        XCTAssertTrue(connected)

        let preparation = try XCTUnwrap(record.preparation)
        let url = preparation.url.absoluteString
        XCTAssertTrue(url.contains("token=abc"), url)
        XCTAssertTrue(url.contains("fromScript=1"), "前置脚本照跑（与 HTTP / SSE 共用 RequestExecution.prepare）：\(url)")
        let headerNames = preparation.headers.map(\.name)
        XCTAssertTrue(headerNames.contains("X-Custom"), "\(headerNames)")
        XCTAssertTrue(headerNames.contains("X-From-Script"), "前置脚本设的请求头进握手：\(headerNames)")

        fake.emit(.connected(protocolName: nil))
        let open = await waitUntil { model.wsStream?.phase == .open }
        XCTAssertTrue(open)
        XCTAssertEqual(model.wsStream?.handshakeStatusCode, 101)
    }

    // MARK: - 握手 / 收消息

    func testConnectOpenThenReceivesTextAndBinaryInOrder() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        fake.negotiatedProtocolName = "chat"
        let connecting = await startConnecting(model, fake)
        XCTAssertTrue(connecting)
        fake.emit(.connected(protocolName: "chat"))
        let opened = await waitUntil { model.wsStream?.phase == .open }
        XCTAssertTrue(opened, "收到 .connected 后应进入在线")

        let state0 = try XCTUnwrap(model.wsStream)
        XCTAssertEqual(state0.phase, .open)
        XCTAssertEqual(state0.handshakeStatusCode, 101)
        XCTAssertEqual(state0.protocolName, "chat")
        XCTAssertTrue(state0.isActive)
        XCTAssertNil(state0.durationMs, "还在进行中不算耗时")
        XCTAssertNil(state0.errorMessage)
        XCTAssertTrue(model.isSending, "连接开着也算发送中（禁止并发发送）")
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state0), "在线 · 子协议 chat")

        let t0 = Date()
        fake.emit(.text("hello"))
        fake.emit(.binary(byteCount: 2048, preview: Data([0xab, 0xcd, 0xef])))
        fake.emit(.text("第二条"))
        let gotAll = await waitUntil { (model.wsStream?.messages.count ?? 0) == 3 }
        XCTAssertTrue(gotAll, "三条消息按序追加")

        let state = try XCTUnwrap(model.wsStream)
        XCTAssertEqual(state.messages.map(\.direction), [.received, .received, .received])
        XCTAssertEqual(state.messages.map(\.kind), [.text, .binary, .text])
        XCTAssertEqual(state.messages.map(\.id), [1, 2, 3])
        XCTAssertEqual(state.messages[0].text, "hello")
        XCTAssertEqual(state.messages[0].byteCount, 5, "文本字节数按 UTF-8")
        XCTAssertEqual(state.messages[1].preview, Data([0xab, 0xcd, 0xef]))
        XCTAssertEqual(state.messages[1].byteCount, 2048)
        XCTAssertNil(state.messages[1].text)
        XCTAssertEqual(state.messages[2].text, "第二条")
        XCTAssertEqual(state.messages[2].byteCount, "第二条".utf8.count)
        XCTAssertEqual(state.receivedCount, 3)
        XCTAssertEqual(state.sentCount, 0)
        XCTAssertEqual(state.droppedCount, 0)
        XCTAssertTrue(state.messages.allSatisfy { $0.time >= t0.addingTimeInterval(-0.001) })
    }

    func testMessageRetentionLimitTrimsOldestAndCountsDropped() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.wsMessageBuffer = WebSocketMessageBuffer(maxMessages: 3, maxTextBytes: 1024)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)

        for index in 1...5 {
            fake.emit(.text("m\(index)"))
        }
        let gotAll = await waitUntil { (model.wsStream?.receivedCount ?? 0) == 5 }
        XCTAssertTrue(gotAll)

        let state = try XCTUnwrap(model.wsStream)
        XCTAssertEqual(state.messages.map(\.text), ["m3", "m4", "m5"], "超过条数上限丢最旧的，保留最近 3 条")
        XCTAssertEqual(state.messages.map(\.id), [3, 4, 5])
        XCTAssertEqual(state.receivedCount, 5, "累计计数包含被挤掉的")
        XCTAssertEqual(state.droppedCount, 2)
        XCTAssertTrue(WSDisplaySupport.countsText(sent: state.sentCount, received: state.receivedCount, dropped: state.droppedCount).contains("丢弃 2"))
    }

    func testTextByteBudgetTrimsOldestAndCountsDropped() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.wsMessageBuffer = WebSocketMessageBuffer(maxMessages: 500, maxTextBytes: 10)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)

        fake.emit(.text("123456"))   // 6 字节
        fake.emit(.text("abcdef"))   // 6 → 12 > 10：丢第一条 → 剩 6
        fake.emit(.binary(byteCount: 4096, preview: Data([0x00])))  // 二进制不占文本预算
        let gotAll = await waitUntil { (model.wsStream?.receivedCount ?? 0) == 3 }
        XCTAssertTrue(gotAll)

        let state = try XCTUnwrap(model.wsStream)
        XCTAssertEqual(state.messages.map(\.kind), [.text, .binary])
        XCTAssertEqual(state.messages.first?.text, "abcdef")
        XCTAssertEqual(state.droppedCount, 1)
        XCTAssertEqual(state.receivedCount, 3)
    }

    // MARK: - 发送文本

    func testSendTextAppendsSentMessageAndCallsSession() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)

        let ok = await model.sendWebSocketMessage(text: "ping from app")
        XCTAssertTrue(ok)
        XCTAssertEqual(fake.sentTexts, ["ping from app"])
        let state = try XCTUnwrap(model.wsStream)
        XCTAssertEqual(state.messages.count, 1)
        XCTAssertEqual(state.messages[0].direction, .sent)
        XCTAssertEqual(state.messages[0].kind, .text)
        XCTAssertEqual(state.messages[0].text, "ping from app")
        XCTAssertEqual(state.messages[0].byteCount, "ping from app".utf8.count)
        XCTAssertEqual(state.sentCount, 1)
        XCTAssertEqual(state.receivedCount, 0)
        XCTAssertNil(state.sendError)

        // 收发混排按发生顺序进时间线
        fake.emit(.text("echo: ping from app"))
        let echoed = await waitUntil { (model.wsStream?.messages.count ?? 0) == 2 }
        XCTAssertTrue(echoed)
        XCTAssertEqual(model.wsStream?.messages.map(\.direction), [.sent, .received])
    }

    func testSendOver256KBShowsInlineErrorWithoutAppendingAndConnectionSurvives() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)

        let oversized = String(repeating: "a", count: WebSocketLimits.default.maxOutgoingTextBytes + 1)
        let ok = await model.sendWebSocketMessage(text: oversized)
        XCTAssertFalse(ok, "超 256 KB：Core 抛 outgoingMessageTooLarge，App 捕获返回 false")
        XCTAssertTrue(fake.sentTexts.isEmpty, "超限消息不发送")
        let state = try XCTUnwrap(model.wsStream)
        XCTAssertTrue(state.messages.isEmpty, "失败不追加时间线")
        XCTAssertEqual(state.sentCount, 0)
        let error = try XCTUnwrap(state.sendError)
        XCTAssertTrue(error.contains("过大"), error)
        XCTAssertTrue(error.contains("262144"), "文案带上限：\(error)")
        XCTAssertEqual(state.phase, .open, "发送失败不影响连接")

        // 恰好 256 KB：可以发；成功后清掉内联错误
        let exact = String(repeating: "b", count: WebSocketLimits.default.maxOutgoingTextBytes)
        let okExact = await model.sendWebSocketMessage(text: exact)
        XCTAssertTrue(okExact)
        XCTAssertNil(model.wsStream?.sendError)
        XCTAssertEqual(model.wsStream?.sentCount, 1)
        XCTAssertEqual(model.wsStream?.messages.first?.byteCount, WebSocketLimits.default.maxOutgoingTextBytes)
    }

    func testSendWhenNotOpenFailsInlineWithoutCallingSession() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let connecting = await startConnecting(model, fake)
        XCTAssertTrue(connecting)

        let okWhileConnecting = await model.sendWebSocketMessage(text: "too early")
        XCTAssertFalse(okWhileConnecting)
        XCTAssertTrue(fake.sentTexts.isEmpty)
        XCTAssertEqual(model.wsStream?.sendError, "连接未打开，无法发送")

        fake.emit(.failed(WebSocketFailure(kind: .transport, message: "连接被拒")))
        let failed = await waitUntil { model.wsStream?.phase == .failed }
        XCTAssertTrue(failed)

        let okAfterFail = await model.sendWebSocketMessage(text: "still too early")
        XCTAssertFalse(okAfterFail)
        XCTAssertTrue(fake.sentTexts.isEmpty)
        XCTAssertEqual(model.wsStream?.messages.count, 0)
    }

    func testSendEmptyMessageIsRejectedInline() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)

        let ok = await model.sendWebSocketMessage(text: "")
        XCTAssertFalse(ok)
        XCTAssertTrue(fake.sentTexts.isEmpty)
        XCTAssertEqual(model.wsStream?.sendError, "消息不能为空")
        XCTAssertTrue(model.wsStream?.messages.isEmpty ?? false)
    }

    // MARK: - Ping

    func testPingUpdatesLatency() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        fake.pingDelayNanoseconds = 20_000_000
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)

        XCTAssertNil(model.wsStream?.lastPingMs)
        await model.pingWebSocket()
        XCTAssertEqual(fake.pingCount, 1)
        let state = try XCTUnwrap(model.wsStream)
        XCTAssertFalse(state.isPinging)
        XCTAssertNil(state.pingError)
        let latency = try XCTUnwrap(state.lastPingMs)
        XCTAssertGreaterThanOrEqual(latency, 5, "20ms 延迟应被测到（墙钟）")
        XCTAssertEqual(WSDisplaySupport.pingText(lastPingMs: latency, isPinging: false, failed: false), String(format: "%.0f ms", latency))
    }

    func testPingFailureRecordsInlineError() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)

        fake.pingError = WebSocketClientError.pingTimeout(seconds: 5)
        await model.pingWebSocket()
        let state = try XCTUnwrap(model.wsStream)
        XCTAssertFalse(state.isPinging)
        XCTAssertNil(state.lastPingMs)
        let error = try XCTUnwrap(state.pingError)
        XCTAssertTrue(error.contains("超时"), error)
        XCTAssertEqual(WSDisplaySupport.pingText(lastPingMs: nil, isPinging: false, failed: true), "失败")
        XCTAssertEqual(state.phase, .open, "ping 失败不代表连接断开")
    }

    // MARK: - 关闭 / 失败 / 断开 / 停止

    func testServerCloseMarksClosedKeepsMessagesAndRecordsHistory() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)
        fake.emit(.text("bye soon"))
        let got = await waitUntil { (model.wsStream?.messages.count ?? 0) == 1 }
        XCTAssertTrue(got)

        fake.emit(.closed(WebSocketCloseInfo(code: .goingAway, reason: "服务器维护", wasClean: true)))
        let closed = await waitUntil { model.wsStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(closed, "收到 .closed 后进入已断开、发送结束")

        let state = try XCTUnwrap(model.wsStream)
        XCTAssertEqual(state.phase, .closed)
        XCTAssertEqual(state.closeCode, 1001)
        XCTAssertEqual(state.closeReason, "服务器维护")
        XCTAssertEqual(state.closeWasClean, true)
        XCTAssertNil(state.errorMessage)
        XCTAssertEqual(state.messages.map(\.text), ["bye soon"], "已收到的消息保留")
        XCTAssertNotNil(state.durationMs)
        XCTAssertFalse(state.isActive)
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "已断开 · 1001 离开 · 原因：服务器维护")
        XCTAssertNil(model.responseError, "WebSocket 不走 responseError（看 wsStream）")
        XCTAssertNil(model.response)

        XCTAssertEqual(model.historyEntries.count, 1, "正常关闭记一条历史")
        let entry = try XCTUnwrap(model.historyEntries.first)
        XCTAssertEqual(entry.request.requestMode, .websocket)
        XCTAssertEqual(entry.statusCode, 101)
        XCTAssertNil(entry.responsePreview, "消息全文不落历史")
        XCTAssertNil(entry.byteCount)
        XCTAssertNil(entry.errorMessage)
        XCTAssertEqual(entry.finalURL, "ws://127.0.0.1:8080/echo")
        XCTAssertNotNil(entry.durationMs)
    }

    func testFailureMarksFailedSetsErrorAndRecordsHistory() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        fake.handshakeStatusCode = nil
        let connecting = await startConnecting(model, fake)
        XCTAssertTrue(connecting)

        fake.emit(.failed(WebSocketFailure(kind: .handshakeStatus(401), message: "握手失败：HTTP 401", statusCode: 401)))
        let failed = await waitUntil { model.wsStream?.phase == .failed && !model.isSending }
        XCTAssertTrue(failed)

        let state = try XCTUnwrap(model.wsStream)
        XCTAssertEqual(state.phase, .failed)
        XCTAssertEqual(state.errorMessage, "握手失败：HTTP 401")
        XCTAssertEqual(state.handshakeStatusCode, 401)
        XCTAssertNotNil(state.durationMs)
        XCTAssertFalse(state.isActive)
        XCTAssertNil(model.responseError)
        XCTAssertEqual(WSDisplaySupport.statusDetail(for: state), "握手失败：HTTP 401")

        XCTAssertEqual(model.historyEntries.count, 1, "失败也记一条历史")
        let entry = try XCTUnwrap(model.historyEntries.first)
        XCTAssertEqual(entry.statusCode, 401)
        XCTAssertEqual(entry.errorMessage, "握手失败：HTTP 401")
        XCTAssertEqual(entry.request.requestMode, .websocket)
    }

    func testDisconnectSendsNormalClosureThenClosesAndRecordsHistory() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)

        model.disconnectWebSocket()
        XCTAssertEqual(fake.closeCalls.count, 1, "「断开」走 Core close(code:reason:)，不是 cancel")
        XCTAssertEqual(fake.closeCalls.first?.code, .normalClosure)
        XCTAssertEqual(fake.closeCalls.first?.reason, nil)

        let closed = await waitUntil { model.wsStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(closed)
        XCTAssertEqual(model.wsStream?.closeCode, 1000)
        XCTAssertEqual(model.wsStream?.closeWasClean, true)
        XCTAssertEqual(model.historyEntries.count, 1, "优雅断开（.closed）记历史")
        XCTAssertEqual(fake.cancelCount, 0)
    }

    func testStopWhileOpenCancelsRecordsNoHistoryAndIgnoresLateEvents() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)
        fake.emit(.text("kept"))
        let got = await waitUntil { (model.wsStream?.messages.count ?? 0) == 1 }
        XCTAssertTrue(got)

        model.stopWebSocket()
        XCTAssertEqual(model.wsStream?.phase, .stopped, "停止立即生效")
        XCTAssertFalse(model.isSending)
        XCTAssertEqual(fake.cancelCount, 1, "停止走 session.cancel()（不发 close 帧）")
        XCTAssertTrue(fake.closeCalls.isEmpty)
        XCTAssertEqual(model.wsStream?.messages.map(\.text), ["kept"], "已收到的消息保留")
        XCTAssertNotNil(model.wsStream?.durationMs)
        XCTAssertTrue(model.historyEntries.isEmpty, "用户停止不记历史（与 HTTP 取消 / SSE 停止一致）")

        // 停止后的迟到事件不得再改状态
        fake.emit(.text("late"))
        fake.emit(.closed(WebSocketCloseInfo(code: .normalClosure, reason: nil, wasClean: true)))
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(model.wsStream?.messages.count, 1)
        XCTAssertEqual(model.wsStream?.phase, .stopped)
        XCTAssertTrue(model.historyEntries.isEmpty)
    }

    func testStopWhileConnectingCancelsSessionAndEndsSending() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let connecting = await startConnecting(model, fake)
        XCTAssertTrue(connecting)

        // 还没握上手时点「断开」= 直接取消（connect 阶段没有 close 帧可发）
        model.disconnectWebSocket()
        XCTAssertEqual(model.wsStream?.phase, .stopped)
        XCTAssertEqual(fake.cancelCount, 1)
        XCTAssertTrue(fake.closeCalls.isEmpty)
        XCTAssertFalse(model.isSending)
        XCTAssertTrue(model.historyEntries.isEmpty)
    }

    func testCancelRoutesToStopWebSocket() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)

        model.cancel() // ⌘. / 菜单「取消」
        XCTAssertEqual(model.wsStream?.phase, .stopped)
        XCTAssertFalse(model.isSending)
        XCTAssertNil(model.responseError, "停止 WebSocket 不写「请求已取消」")
        XCTAssertEqual(fake.cancelCount, 1)
        XCTAssertTrue(model.historyEntries.isEmpty)
    }

    // MARK: - 清空 / 切走 / 新发送 / 并发

    func testClearWebSocketMessagesResetsTimelineButKeepsConnection() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)
        fake.emit(.text("a"))
        fake.emit(.text("b"))
        let sent = await model.sendWebSocketMessage(text: "c")
        XCTAssertTrue(sent)
        let got = await waitUntil { (model.wsStream?.messages.count ?? 0) == 3 }
        XCTAssertTrue(got)

        model.clearWebSocketMessages()
        let state = try XCTUnwrap(model.wsStream)
        XCTAssertTrue(state.messages.isEmpty)
        XCTAssertEqual(state.sentCount, 0)
        XCTAssertEqual(state.receivedCount, 0)
        XCTAssertEqual(state.droppedCount, 0)
        XCTAssertEqual(state.phase, .open, "清空消息不动连接")

        // 清空后继续收发：id 从 1 重新计
        fake.emit(.text("d"))
        let gotAgain = await waitUntil { (model.wsStream?.messages.count ?? 0) == 1 }
        XCTAssertTrue(gotAgain)
        XCTAssertEqual(model.wsStream?.messages.first?.id, 1)
        XCTAssertEqual(model.wsStream?.messages.first?.text, "d")
    }

    func testSwitchingSelectionCancelsActiveWebSocketAndClearsState() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()

        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)
        model.saveDraft()
        let wsID = model.draftID

        model.newRequest()
        model.draftURL = "https://api.test/other"
        model.saveDraft()
        let otherID = model.draftID

        model.selectOnly(wsID)
        XCTAssertEqual(model.draftRequestMode, .websocket)
        let fake2 = FakeWebSocketSession()
        attachFake(model, fake2)
        model.send()
        let connected = await waitUntil { model.wsSession === fake2 && model.wsStream?.phase == .connecting }
        XCTAssertTrue(connected)
        fake2.emit(.connected(protocolName: nil))
        let opened2 = await waitUntil { model.wsStream?.phase == .open }
        XCTAssertTrue(opened2)

        model.selectOnly(otherID)
        XCTAssertNil(model.wsStream, "切走即清掉 WS 状态（不落到新选中的请求上）")
        XCTAssertFalse(model.isSending)
        XCTAssertEqual(fake2.cancelCount, 1, "切走取消旧连接")
        XCTAssertNil(model.response)
        XCTAssertNil(model.responseError)
        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNil(model.wsStream)
        XCTAssertTrue(model.historyEntries.isEmpty, "被切走取消的连接不记历史")
        XCTAssertEqual(model.draftID, otherID)

        // 切回原 WebSocket 请求：重新连接会建新会话
        model.selectOnly(wsID)
        let fake3 = FakeWebSocketSession()
        attachFake(model, fake3)
        model.send()
        let reconnected = await waitUntil { model.wsSession === fake3 }
        XCTAssertTrue(reconnected)
        model.stopWebSocket()
    }

    func testStartingHTTPSendClearsFinishedWebSocketState() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)
        fake.emit(.closed(WebSocketCloseInfo(code: .normalClosure, reason: nil, wasClean: true)))
        let closed = await waitUntil { model.wsStream?.phase == .closed && !model.isSending }
        XCTAssertTrue(closed)
        XCTAssertNotNil(model.wsStream)

        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("plain".utf8)))
        model.draftRequestMode = .http
        model.draftURL = "https://api.test/plain"
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertNil(model.wsStream, "普通 HTTP 发送清掉 WS 状态")
        XCTAssertEqual(model.response?.statusCode, 200)
        XCTAssertEqual(model.historyEntries.count, 2, "WS 一条 + HTTP 一条")
    }

    func testSendWhileWebSocketActiveIsIgnored() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let record = WebSocketConnectRecord()
        let opened = await startOpen(model, fake, record: record)
        XCTAssertTrue(opened)
        XCTAssertEqual(record.calls, 1)

        model.send() // isSending 期间禁止并发发送：直接忽略
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(record.calls, 1, "不建第二条连接")
        XCTAssertEqual(model.wsSession === fake, true)
        XCTAssertEqual(model.wsStream?.phase, .open)
        model.stopWebSocket()
    }

    func testSendingFromHTTPWhileWebSocketActiveIsStillIgnored() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpen(model, fake)
        XCTAssertTrue(opened)

        // 即使把草稿切回 HTTP，连接开着时 isSending 仍为 true：send() 直接忽略，不会另发 HTTP
        model.draftRequestMode = .http
        model.draftURL = "https://api.test/plain"
        HistoryStubURLProtocol.reset(.init(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("plain".utf8)))
        model.send()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(model.response, "连接开着时不并发发 HTTP")
        XCTAssertNotNil(model.wsStream)
        XCTAssertTrue(model.isSending)
        model.draftRequestMode = .websocket
        model.stopWebSocket()
    }

    // MARK: - 准备失败 / 协议校验 / 前置脚本中止

    func testPrepareFailureForUnsupportedSchemeMarksFailedAndRecordsHistory() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let record = WebSocketConnectRecord()

        model.newRequest()
        model.draftRequestMode = .websocket
        model.draftURL = "ftp://example.com/socket"
        attachFake(model, fake, record: record)
        model.send()
        // prepare 阶段就失败（不会走到连接器）：等 failed
        let failed = await waitUntil { model.wsStream?.phase == .failed && !model.isSending }
        XCTAssertTrue(failed, "ftp:// 在 WebSocket 模式应准备失败")
        XCTAssertEqual(record.calls, 0, "不支持的协议不建会话")

        let message = try XCTUnwrap(model.wsStream?.errorMessage)
        XCTAssertTrue(message.hasPrefix("请求失败"), message)
        XCTAssertTrue(message.contains("不支持的 URL 协议"), message)
        XCTAssertNil(model.wsStream?.handshakeStatusCode)
        XCTAssertEqual(model.historyEntries.count, 1)
        let entry = try XCTUnwrap(model.historyEntries.first)
        XCTAssertEqual(entry.request.requestMode, .websocket)
        XCTAssertNotNil(entry.errorMessage)
    }

    func testPreRequestScriptAbortDoesNotConnect() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let record = WebSocketConnectRecord()

        model.newRequest()
        model.draftRequestMode = .websocket
        model.draftURL = "ws://127.0.0.1:8080/echo"
        model.draftPreRequestScript = "throw new Error('boom');"
        attachFake(model, fake, record: record)
        model.send()

        let failed = await waitUntil { model.wsStream?.phase == .failed && !model.isSending }
        XCTAssertTrue(failed)
        let message = try XCTUnwrap(model.wsStream?.errorMessage)
        XCTAssertTrue(message.contains("前置脚本出错"), message)
        XCTAssertNotNil(model.executionResult?.preRequestError, "脚本错误结果保留给「测试」区展示")
        XCTAssertEqual(record.calls, 0, "前置脚本报错不建连接")
        XCTAssertEqual(model.historyEntries.count, 1)
        XCTAssertEqual(model.historyEntries.first?.request.requestMode, .websocket)
    }

    private func collectionFileText(_ root: URL) throws -> String {
        let directory = root.appendingPathComponent("collections", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        return try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }
}
