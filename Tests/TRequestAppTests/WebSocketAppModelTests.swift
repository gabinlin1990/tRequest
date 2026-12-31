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

/// WebSocket 补齐：后置脚本 / 断言求值（每条入站文本消息）+ 二进制文件发送。
@MainActor
extension WebSocketAppModelTests {

    /// 新建一条带后置脚本 / 断言 / 握手响应头的 WebSocket 草稿并连上（`.connected` 已处理）。
    private func startOpenConfigured(
        _ model: AppModel,
        _ fake: FakeWebSocketSession,
        postScript: String = "",
        assertions: [AssertionRule] = [],
        handshakeHeaders: [String: String] = [:],
        url: String = "ws://127.0.0.1:8080/echo"
    ) async -> Bool {
        model.newRequest()
        model.draftRequestMode = .websocket
        model.draftURL = url
        model.draftPostResponseScript = postScript
        model.draftAssertions = assertions
        fake.handshakeHeaders = handshakeHeaders
        attachFake(model, fake)
        model.send()
        guard await waitUntil({ model.wsSession === fake && model.wsStream?.phase == .connecting }) else { return false }
        fake.emit(.connected(protocolName: nil))
        return await waitUntil { model.wsStream?.phase == .open }
    }

    private func message(_ model: AppModel, id: Int) -> WSMessageItem? {
        model.wsStream?.messages.first(where: { $0.id == id })
    }

    private func waitForCompletedEvaluation(_ model: AppModel, id: Int, timeout: TimeInterval = 5) async -> WSMessageEvaluation? {
        let done = await waitUntil(timeout: timeout) {
            guard let evaluation = model.wsStream?.messages.first(where: { $0.id == id })?.evaluation else { return false }
            if case .pending = evaluation.status { return false }
            return true
        }
        return done ? model.wsStream?.messages.first(where: { $0.id == id })?.evaluation : nil
    }

    // MARK: - 后置脚本（真实 ScriptEngine / JS）

    func testReceivedTextMessageRunsPostScriptAndAttachesResults() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(
            model, fake,
            postScript: """
            console.log('seen ' + pm.response.code);
            console.log(pm.response.text());
            pm.test('has hello', function () {
              pm.expect(pm.response.text()).to.include('hello');
            });
            """
        )
        XCTAssertTrue(opened)
        fake.emit(.text("{\"msg\":\"hello\"}"))
        let evaluationRaw = await waitForCompletedEvaluation(model, id: 1)

        let evaluation = try XCTUnwrap(evaluationRaw)
        XCTAssertEqual(evaluation.status, .completed)
        XCTAssertEqual(evaluation.assertions.map(\.name), ["has hello"])
        XCTAssertEqual(evaluation.assertions.map(\.passed), [true])
        XCTAssertEqual(evaluation.logs, ["seen 101", "{\"msg\":\"hello\"}"])
        XCTAssertNil(evaluation.error)
        XCTAssertEqual(evaluation.assertionSummary, "断言 1/1 通过")
        XCTAssertEqual(message(model, id: 1)?.direction, .received)
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 1)
        XCTAssertEqual(model.wsStream?.assertionFailedCount, 0)
        XCTAssertEqual(model.wsStream?.scriptErrorCount, 0)
        XCTAssertEqual(WSDisplaySupport.rowMarker(for: evaluation), .passed)
        XCTAssertEqual(model.wsStream?.phase, .open, "断言通过不影响连接")
        model.stopWebSocket()
    }

    func testDeclarativeJSONPathAssertionsEvaluateAgainstMessageText() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(
            model, fake,
            assertions: [
                AssertionRule(type: .jsonPathEquals, name: "类型是 greeting", path: "$.type", expected: "greeting"),
                AssertionRule(type: .jsonPathEquals, path: "$.type", expected: "other"),
                AssertionRule(type: .bodyContains, text: "hello"),
                AssertionRule(type: .jsonPathExists, enabled: false, path: "$.disabled")
            ]
        )
        XCTAssertTrue(opened)
        fake.emit(.text("{\"type\":\"greeting\",\"text\":\"hello world\"}"))
        let evaluationRaw = await waitForCompletedEvaluation(model, id: 1)

        let evaluation = try XCTUnwrap(evaluationRaw)
        XCTAssertEqual(evaluation.assertions.map(\.passed), [true, false, true], "启用的三条断言求值，禁用的不算")
        XCTAssertEqual(evaluation.assertions.first?.name, "类型是 greeting")
        XCTAssertEqual(evaluation.passedCount, 2)
        XCTAssertEqual(evaluation.failedCount, 1)
        XCTAssertTrue(evaluation.hasFailedAssertions)
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 2)
        XCTAssertEqual(model.wsStream?.assertionFailedCount, 1)
        XCTAssertEqual(WSDisplaySupport.rowMarker(for: evaluation), .failed)
        XCTAssertEqual(WSDisplaySupport.evaluationBadge(
            passed: model.wsStream?.assertionPassedCount ?? 0,
            failed: model.wsStream?.assertionFailedCount ?? 0
        )?.text, "✗ 1")
        XCTAssertEqual(model.wsStream?.phase, .open, "断言失败不影响连接")
        model.stopWebSocket()
    }

    func testPostScriptPmTestFailureAndStatusAssertionUseHandshakeCode() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(
            model, fake,
            postScript: """
            pm.test('status is 101', function () { pm.response.to.have.status(101); });
            pm.test('intentional fail', function () { pm.expect(pm.response.json().n).to.eql(99); });
            assert.status(101);
            """
        )
        XCTAssertTrue(opened)
        fake.emit(.text("{\"n\":1}"))
        let evaluationRaw = await waitForCompletedEvaluation(model, id: 1)

        let evaluation = try XCTUnwrap(evaluationRaw)
        XCTAssertEqual(evaluation.assertions.map(\.passed), [true, false, true])
        XCTAssertNil(evaluation.error, "pm.test 失败只是断言失败，不是脚本错误")
        XCTAssertEqual(model.wsStream?.assertionFailedCount, 1)
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 2)
        XCTAssertEqual(model.wsStream?.phase, .open)
        XCTAssertNil(model.wsStream?.errorMessage)
        model.stopWebSocket()
    }

    func testDeclarativeStatusAndHeaderAssertionsTargetHandshake() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(
            model, fake,
            assertions: [
                AssertionRule(type: .statusEquals, status: 101),
                AssertionRule(type: .statusIsOk),
                AssertionRule(type: .headerEquals, expected: "t1", header: "X-Trace")
            ],
            handshakeHeaders: ["x-trace": "t1"]
        )
        XCTAssertTrue(opened)
        fake.emit(.text("ping"))
        let evaluationRaw = await waitForCompletedEvaluation(model, id: 1)

        let evaluation = try XCTUnwrap(evaluationRaw)
        XCTAssertEqual(evaluation.assertions.map(\.passed), [true, false, true], "状态码断言针对握手码 101；头断言取握手响应头")
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 2)
        XCTAssertEqual(model.wsStream?.assertionFailedCount, 1)
        model.stopWebSocket()
    }

    func testEachTextMessageGetsOwnEvaluationAndVariablesCarryAcrossMessages() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(
            model, fake,
            postScript: """
            var n = Number(pm.environment.get('n') || 0) + 1;
            pm.environment.set('n', String(n));
            pm.test('seq ' + n, function () { pm.expect(n).to.be.above(0); });
            pm.test('echo ' + n, function () { pm.expect(pm.response.text()).to.eql('m' + n); });
            """
        )
        XCTAssertTrue(opened)
        fake.emit(.text("m1"))
        let firstRaw = await waitForCompletedEvaluation(model, id: 1)

        let first = try XCTUnwrap(firstRaw)
        XCTAssertEqual(first.assertions.map(\.name), ["seq 1", "echo 1"])
        XCTAssertEqual(first.assertions.map(\.passed), [true, true])

        fake.emit(.text("m2"))
        let secondRaw = await waitForCompletedEvaluation(model, id: 2)

        let second = try XCTUnwrap(secondRaw)
        XCTAssertEqual(second.assertions.map(\.name), ["seq 2", "echo 2"], "第二条消息看到第一条脚本写的环境变量")
        XCTAssertEqual(second.assertions.map(\.passed), [true, true])

        XCTAssertEqual(model.wsStream?.assertionPassedCount, 4)
        XCTAssertEqual(model.wsStream?.assertionFailedCount, 0)
        XCTAssertNotNil(message(model, id: 1)?.evaluation)
        XCTAssertNotNil(message(model, id: 2)?.evaluation)

        // 发出的消息不求值
        let sent = await model.sendWebSocketMessage(text: "out")
        XCTAssertTrue(sent)
        let sentItem = try XCTUnwrap(model.wsStream?.messages.last)
        XCTAssertEqual(sentItem.direction, .sent)
        XCTAssertNil(sentItem.evaluation)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 4, "发出消息不触发后置脚本")
        model.stopWebSocket()
    }

    func testPostScriptErrorIsRecordedWithoutBreakingConnectionOrLaterMessages() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(
            model, fake,
            postScript: """
            pm.test('before boom', function () { pm.expect(1).to.eql(1); });
            throw new Error('boom');
            """
        )
        XCTAssertTrue(opened)
        fake.emit(.text("x"))
        let firstRaw = await waitForCompletedEvaluation(model, id: 1)

        let first = try XCTUnwrap(firstRaw)
        XCTAssertEqual(first.status, .completed)
        XCTAssertNotNil(first.error)
        XCTAssertEqual(first.error?.kind, .runtime)
        XCTAssertTrue(first.error?.message.contains("boom") ?? false)
        XCTAssertEqual(first.assertions.map(\.passed), [true], "出错前的断言保留")
        XCTAssertEqual(model.wsStream?.scriptErrorCount, 1)
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 1)
        XCTAssertEqual(model.wsStream?.phase, .open, "脚本异常不断连接")
        XCTAssertEqual(WSDisplaySupport.rowMarker(for: first), .scriptError)

        fake.emit(.text("y"))
        let secondRaw = await waitForCompletedEvaluation(model, id: 2)

        let second = try XCTUnwrap(secondRaw)
        XCTAssertNotNil(second.error)
        XCTAssertEqual(second.assertions.map(\.passed), [true])
        XCTAssertEqual(model.wsStream?.scriptErrorCount, 2, "后续消息照常求值")
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 2)
        model.stopWebSocket()
    }

    func testDeclarativeAssertionsRunBeforePostScriptAssertions() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(
            model, fake,
            postScript: "assert.bodyContains('hi');",
            assertions: [AssertionRule(type: .jsonPathExists, path: "$.a")]
        )
        XCTAssertTrue(opened)
        fake.emit(.text("{\"a\":1,\"text\":\"hi\"}"))
        let evaluationRaw = await waitForCompletedEvaluation(model, id: 1)

        let evaluation = try XCTUnwrap(evaluationRaw)
        XCTAssertEqual(evaluation.assertions.map(\.kind), [.jsonPathExists, .bodyContains])
        XCTAssertEqual(evaluation.assertions.map(\.passed), [true, true])
        model.stopWebSocket()
    }

    func testPendingEvaluationBacklogMarksMessageSkipped() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.wsEvaluationLimits.maxPendingEvaluations = 0
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake, postScript: "pm.test('should not run', function () { throw new Error('ran'); });")
        XCTAssertTrue(opened)
        fake.emit(.text("a"))
        let evaluationRaw = await waitForCompletedEvaluation(model, id: 1)

        let evaluation = try XCTUnwrap(evaluationRaw)
        XCTAssertEqual(evaluation.status, .skipped(.backlog))
        XCTAssertTrue(evaluation.assertions.isEmpty)
        XCTAssertNil(evaluation.error)
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 0)
        XCTAssertEqual(model.wsStream?.scriptErrorCount, 0)
        XCTAssertEqual(model.wsStream?.phase, .open)
        XCTAssertNil(WSDisplaySupport.rowMarker(for: evaluation))
        model.stopWebSocket()
    }

    func testEvaluationResultsRetentionLimitTrimsOldestButKeepsCumulativeCounters() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.wsEvaluationLimits.maxRetainedEvaluations = 2
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake, postScript: "pm.test('ok', function () { pm.expect(1).to.eql(1); });")
        XCTAssertTrue(opened)
        for index in 1...3 {
            fake.emit(.text("m\(index)"))
            _ = await waitForCompletedEvaluation(model, id: index)
        }
        XCTAssertNil(message(model, id: 1)?.evaluation, "只留最近 2 条消息的求值结果")
        XCTAssertNotNil(message(model, id: 2)?.evaluation)
        XCTAssertNotNil(message(model, id: 3)?.evaluation)
        XCTAssertEqual(model.wsStream?.messages.map(\.id), [1, 2, 3], "被清掉结果的旧消息仍在时间线里")
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 3, "顶栏累计数不受结果保留上限影响")
        model.stopWebSocket()
    }

    func testClearWebSocketMessagesResetsEvaluationStateAndCounters() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake, postScript: "pm.test('ok', function () { pm.expect(1).to.eql(1); });")
        XCTAssertTrue(opened)
        fake.emit(.text("first"))
        _ = await waitForCompletedEvaluation(model, id: 1)
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 1)

        model.clearWebSocketMessages()
        XCTAssertEqual(model.wsStream?.messages.count, 0)
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 0)
        XCTAssertEqual(model.wsStream?.assertionFailedCount, 0)
        XCTAssertEqual(model.wsStream?.scriptErrorCount, 0)

        fake.emit(.text("again"))
        let evaluationRaw = await waitForCompletedEvaluation(model, id: 1)

        let evaluation = try XCTUnwrap(evaluationRaw)
        XCTAssertEqual(evaluation.assertions.map(\.passed), [true], "清空后 id 从 1 重新计，求值仍照常挂到新消息上")
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 1, "旧结果不会混进清空后的计数")
        model.stopWebSocket()
    }

    func testBinaryInboundMessageIsSkippedWhenScriptConfiguredButEvaluatedTextStillRuns() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake, postScript: "pm.test('text only', function () { pm.expect(pm.response.text()).to.eql('hello'); });")
        XCTAssertTrue(opened)
        fake.emit(.binary(byteCount: 2048, preview: Data([0x01, 0x02, 0x03])))
        fake.emit(.text("hello"))
        let binaryEvaluationRaw = await waitForCompletedEvaluation(model, id: 1)

        let binaryEvaluation = try XCTUnwrap(binaryEvaluationRaw)
        XCTAssertEqual(binaryEvaluation.status, .skipped(.binary))
        XCTAssertTrue(binaryEvaluation.assertions.isEmpty)
        XCTAssertNil(binaryEvaluation.error)
        XCTAssertEqual(WSDisplaySupport.skippedReasonText(.binary), "二进制消息不跑后置脚本与断言")
        XCTAssertNil(WSDisplaySupport.rowMarker(for: binaryEvaluation))

        let textEvaluationRaw = await waitForCompletedEvaluation(model, id: 2)


        let textEvaluation = try XCTUnwrap(textEvaluationRaw)
        XCTAssertEqual(textEvaluation.status, .completed)
        XCTAssertEqual(textEvaluation.assertions.map(\.passed), [true])
        XCTAssertEqual(message(model, id: 1)?.kind, .binary)
        XCTAssertEqual(message(model, id: 2)?.kind, .text)
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 1)
        XCTAssertEqual(model.wsStream?.phase, .open)
        model.stopWebSocket()
    }

    func testMessagesWithoutScriptOrAssertionsHaveNoEvaluation() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake)
        XCTAssertTrue(opened)
        fake.emit(.text("plain"))
        fake.emit(.binary(byteCount: 4, preview: Data([1, 2, 3, 4])))
        let appeared = await waitUntil { model.wsStream?.messages.count == 2 }
        XCTAssertTrue(appeared)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(message(model, id: 1)?.evaluation, "没配置后置脚本 / 断言：连文本消息也不带求值结果")
        XCTAssertNil(message(model, id: 2)?.evaluation, "没配置时二进制消息不带「跳过」标记")
        XCTAssertEqual(model.wsStream?.assertionPassedCount, 0)
        model.stopWebSocket()
    }

    // MARK: - 二进制发送

    func testSendWebSocketBinaryAppendsSentMessageWithPreview() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake)
        XCTAssertTrue(opened)
        let data = Data((0..<100).map { UInt8($0) })
        let sent = await model.sendWebSocketBinary(data: data, filename: "blob.bin")
        XCTAssertTrue(sent)
        XCTAssertEqual(fake.sentBinaries, [data], "FakeWebSocketSession 收到 send(binary:)")
        let item = try XCTUnwrap(model.wsStream?.messages.last)
        XCTAssertEqual(item.direction, .sent)
        XCTAssertEqual(item.kind, .binary)
        XCTAssertEqual(item.byteCount, 100)
        XCTAssertEqual(item.preview, data.prefix(WSModelLimits.binaryPreviewDisplayBytes), "只留前 64 字节预览")
        XCTAssertNil(item.text)
        XCTAssertEqual(model.wsStream?.sentCount, 1)
        XCTAssertNil(model.wsStream?.sendError)
        XCTAssertFalse(model.wsStream?.isSendingBinary ?? true)
        XCTAssertTrue((model.message ?? "").contains("blob.bin"))
        XCTAssertEqual(model.wsStream?.phase, .open)
        model.stopWebSocket()
    }

    func testSendWebSocketBinaryRejectsOversizeAndEmptyWithoutSending() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.webSocketLimits = WebSocketLimits(maxOutgoingBinaryBytes: 8)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake)
        XCTAssertTrue(opened)

        let tooBig = await model.sendWebSocketBinary(data: Data(repeating: 0xab, count: 9), filename: nil)
        XCTAssertFalse(tooBig)
        XCTAssertTrue(model.wsStream?.sendError?.contains("二进制消息过大") ?? false, "超限内联报错：\(model.wsStream?.sendError ?? "nil")")
        XCTAssertTrue(model.wsStream?.sendError?.contains("9") ?? false)
        XCTAssertTrue(model.wsStream?.sendError?.contains("8") ?? false)
        XCTAssertTrue(fake.sentBinaries.isEmpty, "超限不发送")
        XCTAssertTrue(model.wsStream?.messages.isEmpty ?? false, "超限不追加消息")
        XCTAssertEqual(model.wsStream?.phase, .open, "超限不断连接")

        let empty = await model.sendWebSocketBinary(data: Data(), filename: nil)
        XCTAssertFalse(empty)
        XCTAssertEqual(model.wsStream?.sendError, "文件为空，无法发送")
        XCTAssertTrue(fake.sentBinaries.isEmpty)

        // 上限边界（恰好 8 字节）可以发，成功后清掉内联错误
        let boundary = Data(repeating: 0x01, count: 8)
        let ok = await model.sendWebSocketBinary(data: boundary, filename: nil)
        XCTAssertTrue(ok)
        XCTAssertEqual(fake.sentBinaries, [boundary])
        XCTAssertNil(model.wsStream?.sendError)
        XCTAssertEqual(model.wsStream?.messages.last?.preview, boundary)
        XCTAssertEqual(model.wsStream?.messages.last?.byteCount, 8)
        model.stopWebSocket()
    }

    func testSendWebSocketBinaryWhenNotOpenFailsInlineWithoutCallingSession() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake)
        XCTAssertTrue(opened)
        model.stopWebSocket()
        XCTAssertEqual(model.wsStream?.phase, .stopped)

        let sent = await model.sendWebSocketBinary(data: Data([1, 2, 3]), filename: nil)
        XCTAssertFalse(sent)
        XCTAssertEqual(model.wsStream?.sendError, "连接未打开，无法发送")
        XCTAssertTrue(fake.sentBinaries.isEmpty)
        XCTAssertNotNil(model.wsStream, "停止后的状态保留，内联错误可见")
    }

    func testSendWebSocketBinarySurfacesSessionErrorInline() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        fake.binarySendError = WebSocketClientError.closed
        let opened = await startOpenConfigured(model, fake)
        XCTAssertTrue(opened)
        let sent = await model.sendWebSocketBinary(data: Data([9, 9]), filename: nil)
        XCTAssertFalse(sent)
        XCTAssertEqual(model.wsStream?.sendError, "WebSocket 连接已关闭")
        XCTAssertTrue(fake.sentBinaries.isEmpty)
        XCTAssertTrue(model.wsStream?.messages.isEmpty ?? false)
        XCTAssertEqual(model.wsStream?.phase, .open)
        XCTAssertFalse(model.wsStream?.isSendingBinary ?? true)
        model.stopWebSocket()
    }

    func testSendWebSocketBinaryFileReadsAndSendsSmallFile() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake)
        XCTAssertTrue(opened)
        let fileURL = root.appendingPathComponent("payload.bin")
        let data = Data((0..<200).map { UInt8($0 % 251) })
        try data.write(to: fileURL)

        let sent = await model.sendWebSocketBinaryFile(url: fileURL)
        XCTAssertTrue(sent)
        XCTAssertEqual(fake.sentBinaries, [data])
        let item = try XCTUnwrap(model.wsStream?.messages.last)
        XCTAssertEqual(item.direction, .sent)
        XCTAssertEqual(item.kind, .binary)
        XCTAssertEqual(item.byteCount, 200)
        XCTAssertEqual(item.preview, data.prefix(64))
        XCTAssertNil(model.wsStream?.sendError)
        XCTAssertTrue((model.message ?? "").contains("payload.bin"))
        XCTAssertFalse(model.wsStream?.isSendingBinary ?? true)
        model.stopWebSocket()
    }

    func testSendWebSocketBinaryFileRejectsOversizeFileWithoutSending() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.webSocketLimits = WebSocketLimits(maxOutgoingBinaryBytes: 16)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake)
        XCTAssertTrue(opened)
        let bigURL = root.appendingPathComponent("big.bin")
        try Data(repeating: 0x7f, count: 64).write(to: bigURL)

        let rejected = await model.sendWebSocketBinaryFile(url: bigURL)
        XCTAssertFalse(rejected)
        let error = try XCTUnwrap(model.wsStream?.sendError)
        XCTAssertTrue(error.contains("二进制消息过大"), error)
        XCTAssertTrue(error.contains("64"), error)
        XCTAssertTrue(error.contains("16"), error)
        XCTAssertTrue(fake.sentBinaries.isEmpty, "超限文件不发送")
        XCTAssertTrue(model.wsStream?.messages.isEmpty ?? false)
        XCTAssertEqual(model.wsStream?.phase, .open)

        let smallURL = root.appendingPathComponent("small.bin")
        let small = Data(repeating: 0x02, count: 16)
        try small.write(to: smallURL)
        let accepted = await model.sendWebSocketBinaryFile(url: smallURL)
        XCTAssertTrue(accepted)
        XCTAssertEqual(fake.sentBinaries, [small])
        XCTAssertNil(model.wsStream?.sendError)
        model.stopWebSocket()
    }

    func testSendWebSocketBinaryFileMissingFileFailsInlineWithoutCrashing() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake)
        XCTAssertTrue(opened)
        let missing = root.appendingPathComponent("does-not-exist.bin")
        let sent = await model.sendWebSocketBinaryFile(url: missing)
        XCTAssertFalse(sent)
        let error = try XCTUnwrap(model.wsStream?.sendError)
        XCTAssertTrue(error.hasPrefix("无法读取文件："), error)
        XCTAssertTrue(fake.sentBinaries.isEmpty)
        XCTAssertTrue(model.wsStream?.messages.isEmpty ?? false)
        XCTAssertEqual(model.wsStream?.phase, .open)
        XCTAssertFalse(model.wsStream?.isSendingBinary ?? true)
        model.stopWebSocket()
    }

    func testSendWebSocketBinaryFileWhenNotOpenFailsBeforeReading() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake)
        XCTAssertTrue(opened)
        model.stopWebSocket()
        let fileURL = root.appendingPathComponent("payload.bin")
        try Data([1, 2, 3]).write(to: fileURL)
        let sent = await model.sendWebSocketBinaryFile(url: fileURL)
        XCTAssertFalse(sent)
        XCTAssertEqual(model.wsStream?.sendError, "连接未打开，无法发送")
        XCTAssertTrue(fake.sentBinaries.isEmpty)
    }

    func testClearingWebSocketStateResetsEvaluationConfiguration() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        let fake = FakeWebSocketSession()
        let opened = await startOpenConfigured(model, fake, postScript: "pm.test('ok', function () { pm.expect(1).to.eql(1); });")
        XCTAssertTrue(opened)
        fake.emit(.text("one"))
        _ = await waitForCompletedEvaluation(model, id: 1)
        model.clearWebSocketState()
        XCTAssertNil(model.wsStream)
        XCTAssertNil(model.wsEvaluationRequest)
        XCTAssertTrue(model.wsEvaluationEnvironment.isEmpty)
        XCTAssertFalse(model.hasWebSocketEvaluationConfiguration)
        model.stopWebSocket() // 已清空：无操作
    }
}
