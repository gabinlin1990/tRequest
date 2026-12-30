import Foundation
import TRequestCore

/// AppModel 的 WebSocket 接线（`requestMode == .websocket` 的请求）：连接 / 收消息 / 发送文本 / ping / 断开 / 停止 / 清空。
///
/// 与 SSE（`startSSE`）同一套编排，只是换成 Core 的 `WebSocketClient` / `WebSocketSession`：
/// - **共用前置步骤**：发送代次（`sendGeneration`）防迟到结果、一次发送一个 `CredentialCache`（OAuth2 刷新 + 凭证明文）、
///   后台 `RequestExecution.prepare`（前置脚本照跑、变量解析 / 请求头 / 认证注入 / 继承 / 头校验）；
///   `RequestPreparer` 在 `.websocket` 模式下忽略请求体、方法归一 GET，所以没有外部文件确认（`externalFilePaths` 恒为空）；
/// - **握手**：`WebSocketClient.connect(preparation:timeout:cookieJar:)`——`ws://` / `wss://` 原样，`http` / `https` 映射成
///   `ws` / `wss`，其它协议在 prepare 阶段就报 `WebSocketPreparationError.unsupportedScheme`；握手会带上参数 / 请求头 /
///   认证 / Cookie（手写 `Cookie` 头优先），101 响应的 `Set-Cookie` 存回项目 Cookie Jar（连接成功 / 结束时落盘）；
/// - **不落盘**：消息不进历史、不写响应体，只在 `wsStream.messages` 里保留最近 500 条 / 文本 2 MB
///   （超了丢最旧并计 `droppedCount`）；二进制只留 Core 给的前 64 字节预览 + 总大小；
/// - **不求值**：后置脚本 / 声明式断言第一版不执行（与 SSE 一致），切换请求 / 换项目 / 新一轮发送时取消连接并清状态；
/// - **历史**：连接正常关闭 / 失败时记一条（请求快照 + 状态码 / 耗时 / 错误，`requestMode = .websocket`，无请求体 /
///   响应体预览）；用户点「停止」/ 切走 / 换项目取消不记（与 HTTP「取消不记」、SSE「停止不记」一致）。
extension AppModel {

    // MARK: - 连接

    /// 开始一次 WebSocket 连接（`dispatchSend` 的 `.websocket` 分支）。
    func startWebSocket(request: APIRequest, environment: APIEnvironment?, persistDraftAfterSuccess: Bool) {
        let env = beginWebSocketSend(request: request)
        let generation = env.generation
        let startedAt = env.startedAt

        wsTask = Task { [weak self] in
            // OAuth2 / 自定义 HTTP 凭证：先把用到的令牌刷新好（single-flight），同步的准备阶段再用新 token。
            let credentialIDs = CredentialReferenceScanner.credentialIDs(in: request)
            await env.credentials.refreshTokens(for: credentialIDs)
            // 阶段 1：前置脚本 + 变量解析准备（后台线程；取消 / 切走的结果按代次丢弃）。
            let prepareResult: Result<ExecutionPreparation, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    try RequestExecution.prepare(
                        request,
                        environment: environment,
                        context: env.context,
                        inheritance: env.inheritance,
                        credentials: env.credentials,
                        scriptCredentialProvider: env.scriptCredentialProvider,
                        limits: .default,
                        bodyStorageDirectory: env.cacheDirectory,
                        projectDirectory: env.projectDirectory
                    )
                }
            }.value

            guard let self, self.sendGeneration == generation else { return }

            let scriptPreparation: ExecutionPreparation
            switch prepareResult {
            case .success(let value):
                scriptPreparation = value
            case .failure(let error):
                let errorText = L10n.t("请求失败：\(self.describe(error))", "Request failed: \(self.describe(error))")
                guard self.finishWebSocketAttempt(generation) else { return }
                self.failWebSocket(errorText)
                _ = self.appendHistory(RequestHistoryEntry.failure(
                    request: request,
                    errorMessage: errorText,
                    durationMs: nil,
                    environment: environment
                ))
                return
            }

            self.applyContext(scriptPreparation.context)

            if scriptPreparation.isAborted {
                let reason = scriptPreparation.abortedBy?.message ?? L10n.t("未知错误", "Unknown Error")
                let errorText = L10n.t("前置脚本出错，已中止发送：\(reason)", "Pre-request script error — sending aborted: \(reason)")
                guard self.finishWebSocketAttempt(generation) else { return }
                self.failWebSocket(errorText)
                self.setWebSocketExecutionResult(RequestExecution.abortedResult(scriptPreparation))
                self.message = errorText
                let elapsedMs = Date().timeIntervalSince(startedAt) * 1000
                _ = self.appendHistory(RequestHistoryEntry.failure(
                    request: scriptPreparation.request,
                    errorMessage: errorText,
                    durationMs: elapsedMs,
                    environment: environment
                ))
                return
            }
            guard let preparation = scriptPreparation.preparation else {
                _ = self.finishWebSocketAttempt(generation)
                return
            }
            self.setWebSocketPreparationWarnings(preparation.warnings)
            // 解析过变量的最终地址（wsStream.url 用于状态条 / 历史 finalURL）。
            self.wsStream?.url = preparation.url.absoluteString

            let session: WebSocketSessionProtocol
            do {
                session = try self.makeWebSocketSession(env: env, preparation: preparation)
            } catch {
                let errorText = L10n.t("请求失败：\(self.describe(error))", "Request failed: \(self.describe(error))")
                guard self.finishWebSocketAttempt(generation) else { return }
                self.failWebSocket(errorText)
                _ = self.appendHistory(RequestHistoryEntry.failure(
                    request: request,
                    errorMessage: errorText,
                    durationMs: nil,
                    environment: environment
                ))
                return
            }
            self.wsSession = session
            if let protocolName = session.negotiatedProtocolName {
                self.wsStream?.protocolName = protocolName
            }

            for await event in session.events {
                guard self.sendGeneration == generation else { return }
                self.handleWebSocketEvent(
                    event,
                    generation: generation,
                    request: request,
                    environment: environment,
                    startedAt: startedAt,
                    persistDraftAfterSuccess: persistDraftAfterSuccess
                )
            }

            // 事件流结束：正常路径 Core 一定先给 `.closed` / `.failed`（上面已收尾）；这里兜底流被提前结束的情况。
            guard self.finishWebSocketAttempt(generation) else { return }
            if self.wsStream?.isActive == true {
                self.wsStream?.phase = .closed
                if self.wsStream?.endedAt == nil { self.wsStream?.endedAt = Date() }
            }
        }
    }

    /// 取会话：单测注入的 `webSocketConnector` 优先；默认走 Core `WebSocketClient.connect`（当前网络设置 / 会话配置 / Cookie Jar）。
    private func makeWebSocketSession(
        env: WebSocketSendEnvironment,
        preparation: RequestPreparation
    ) throws -> WebSocketSessionProtocol {
        if let connector = webSocketConnector {
            return try connector(preparation, env.timeout, env.cookieJar)
        }
        let client = WebSocketClient(
            configuration: env.configuration,
            limits: webSocketLimits,
            networkSettings: env.networkSettings
        )
        return try client.connect(preparation: preparation, timeout: env.timeout, cookieJar: env.cookieJar)
    }

    // MARK: - 事件处理

    /// 处理一条 `WebSocketEvent`（`.connected` → 若干 `.text` / `.binary` / `.pong` → 最后 `.closed` 或 `.failed`）。
    private func handleWebSocketEvent(
        _ event: WebSocketEvent,
        generation: Int,
        request: APIRequest,
        environment: APIEnvironment?,
        startedAt: Date,
        persistDraftAfterSuccess: Bool
    ) {
        guard sendGeneration == generation, wsStream != nil else { return }
        switch event {
        case .connected(let protocolName):
            wsStream?.phase = .open
            wsStream?.protocolName = protocolName ?? wsSession?.negotiatedProtocolName
            wsStream?.handshakeStatusCode = wsSession?.handshakeStatusCode ?? 101
            wsStream?.errorMessage = nil
            // 握手 101 响应里的 Set-Cookie 已由 Core 存进 jar：先落盘 + 刷新计数（与 SSE 收尾一致）。
            saveCookieJar()
            if let protocolName, !protocolName.isEmpty {
                message = L10n.t("WebSocket 已连接 · 子协议 \(protocolName)", "WebSocket connected · subprotocol \(protocolName)")
            } else {
                message = L10n.t("WebSocket 已连接", "WebSocket connected")
            }

        case .text(let text):
            appendWebSocketMessage(direction: .received, kind: .text, text: text, byteCount: text.utf8.count)

        case .binary(let byteCount, let preview):
            appendWebSocketMessage(direction: .received, kind: .binary, preview: preview, byteCount: byteCount)

        case .pong:
            // ping 延迟由 `pingWebSocket()` 在 await 返回时计时（Core 的 `ping()` 等 pong 后才返回）；
            // 主动 ping 之外意外收到的 pong 不记延迟。
            break

        case .closed(let info):
            guard finishWebSocketAttempt(generation) else { return }
            wsStream?.phase = .closed
            wsStream?.closeCode = info.code.rawValue
            wsStream?.closeReason = info.reason
            wsStream?.closeWasClean = info.wasClean
            wsStream?.endedAt = Date()
            wsStream?.isPinging = false
            saveCookieJar()
            if let state = wsStream {
                message = "WebSocket \(WSDisplaySupport.statusDetail(for: state))"
            }
            recordWebSocketHistory(
                request: request,
                errorMessage: nil,
                environment: environment,
                startedAt: startedAt
            )
            if persistDraftAfterSuccess {
                _ = persistDraft(announce: false)
            }

        case .failed(let failure):
            guard finishWebSocketAttempt(generation) else { return }
            wsStream?.phase = .failed
            wsStream?.errorMessage = failure.message
            if let status = failure.statusCode { wsStream?.handshakeStatusCode = status }
            wsStream?.endedAt = Date()
            wsStream?.isPinging = false
            saveCookieJar()
            message = failure.message
            recordWebSocketHistory(
                request: request,
                errorMessage: failure.message,
                environment: environment,
                startedAt: startedAt
            )
        }
    }

    /// 结束一次 WebSocket 尝试：只有仍是当前代次才生效（清 `isSending` / 任务 / 会话，并把代次 +1 丢弃迟到事件）。
    @discardableResult
    func finishWebSocketAttempt(_ generation: Int) -> Bool {
        guard sendGeneration == generation else { return false }
        isSending = false
        wsTask = nil
        wsSession = nil
        sendGeneration &+= 1
        return true
    }

    /// 把 WebSocket 状态标成出错（状态条里显示错误文案，不写 `responseError`——WS 分支的响应区看 `wsStream`）。
    private func failWebSocket(_ errorText: String) {
        wsStream?.phase = .failed
        wsStream?.errorMessage = errorText
        wsStream?.endedAt = Date()
        wsStream?.isPinging = false
        message = errorText
    }

    /// 追加一条消息进时间线（`WebSocketMessageBuffer` 负责 500 条 / 2 MB 裁剪 + 丢弃计数），同步计数到 `wsStream`。
    private func appendWebSocketMessage(
        direction: WSDirection,
        kind: WSKind,
        text: String? = nil,
        preview: Data = Data(),
        byteCount: Int
    ) {
        guard wsStream != nil else { return }
        wsMessageBuffer.append(
            direction: direction,
            kind: kind,
            text: text,
            preview: preview,
            byteCount: byteCount
        )
        wsStream?.messages = wsMessageBuffer.items
        wsStream?.droppedCount = wsMessageBuffer.droppedCount
        switch direction {
        case .sent:
            wsStream?.sentCount = (wsStream?.sentCount ?? 0) + 1
        case .received:
            wsStream?.receivedCount = (wsStream?.receivedCount ?? 0) + 1
        }
    }

    // MARK: - 发送 / Ping / 断开 / 停止 / 清空

    /// 发送一条文本消息。成功追加到时间线（↑ 发送）返回 true；失败把文案写进 `wsStream.sendError`（内联提示，
    /// 不弹窗、不加消息）返回 false。
    ///
    /// 上限统一交给 Core（`WebSocketSession.send(text:)` 超 256 KB 抛 `outgoingMessageTooLarge`、不发送），
    /// 这里只负责把 `WebSocketClientError` 的中文说明显示出来；非 `open` 状态直接拒绝（按钮本来就禁用）。
    @discardableResult
    func sendWebSocketMessage(text: String) async -> Bool {
        guard wsStream != nil else { return false }
        guard !text.isEmpty else {
            wsStream?.sendError = L10n.t("消息不能为空", "Message cannot be empty")
            return false
        }
        guard wsStream?.phase == .open, let session = wsSession else {
            wsStream?.sendError = L10n.t("连接未打开，无法发送", "Connection is not open — cannot send")
            return false
        }
        let generation = sendGeneration
        do {
            try await session.send(text: text)
        } catch {
            guard sendGeneration == generation else { return false }
            wsStream?.sendError = describeWebSocketError(error)
            return false
        }
        // await 期间连接可能被停止 / 新发送清掉了：代次变了就不追加。
        guard sendGeneration == generation, wsStream != nil else { return false }
        wsStream?.sendError = nil
        appendWebSocketMessage(direction: .sent, kind: .text, text: text, byteCount: text.utf8.count)
        return true
    }

    /// Ping 一次并记录往返延迟（毫秒）；超时 / 连接已关把错误写进 `wsStream.pingError`。
    func pingWebSocket() async {
        guard wsStream?.phase == .open, let session = wsSession else {
            wsStream?.pingError = L10n.t("连接未打开，无法 Ping", "Connection is not open — cannot ping")
            return
        }
        let generation = sendGeneration
        wsStream?.isPinging = true
        wsStream?.pingError = nil
        let start = Date()
        do {
            try await session.ping(timeout: nil)
        } catch {
            guard sendGeneration == generation else { return }
            wsStream?.isPinging = false
            wsStream?.pingError = describeWebSocketError(error)
            return
        }
        guard sendGeneration == generation else { return }
        wsStream?.isPinging = false
        wsStream?.lastPingMs = max(0, Date().timeIntervalSince(start) * 1000)
        wsStream?.pingError = nil
    }

    /// 「断开」按钮：在线时发 close 帧（`normalClosure`），等 Core 的 `.closed` 事件收尾（相位变「已断开」+ 记历史）；
    /// 还在连接中（没握上手）时等同于「停止」——直接取消。
    func disconnectWebSocket() {
        guard let state = wsStream, state.isActive else { return }
        switch state.phase {
        case .open:
            wsSession?.close(code: .normalClosure, reason: nil)
        case .connecting:
            stopWebSocket()
        default:
            break
        }
    }

    /// 立即停止 / 取消 WebSocket（「停止」/ ⌘. / 切走兜底）：取消任务与会话、相位变「已停止」，已收到的消息保留；不记历史。
    func stopWebSocket() {
        guard let state = wsStream, state.isActive else { return }
        wsTask?.cancel()
        wsTask = nil
        wsSession?.cancel()
        wsSession = nil
        sendGeneration &+= 1
        isSending = false
        wsStream?.phase = .stopped
        if wsStream?.endedAt == nil { wsStream?.endedAt = Date() }
        wsStream?.isPinging = false
        // 握手 101 响应里的 Set-Cookie 已存进 jar：停止后落盘。
        saveCookieJar()
        message = L10n.t("已停止 WebSocket 连接", "WebSocket connection stopped")
    }

    /// 清空当前 WebSocket 的时间线（不断开连接；收发 / 丢弃计数从 0 重新计）。
    func clearWebSocketMessages() {
        guard wsStream != nil else { return }
        wsMessageBuffer.clear()
        wsStream?.messages = []
        wsStream?.droppedCount = 0
        wsStream?.sentCount = 0
        wsStream?.receivedCount = 0
        wsStream?.sendError = nil
        message = L10n.t("已清空 WebSocket 消息", "Cleared WebSocket messages")
    }

    /// 清掉 WebSocket 状态（HTTP / SSE 新发送开始时调）：取消任务与会话、清时间线、`wsStream = nil`。
    func clearWebSocketState() {
        wsTask?.cancel()
        wsSession?.cancel()
        wsTask = nil
        wsSession = nil
        wsStream = nil
        wsMessageBuffer.clear()
    }

    // MARK: - 错误文案 / 历史

    /// WebSocket 错误文案：`WebSocketClientError` / `WebSocketPreparationError` 用自己的中文说明；其它走 `describe`。
    func describeWebSocketError(_ error: Error) -> String {
        if let wsError = error as? WebSocketClientError {
            return wsError.description
        }
        if let preparationError = error as? WebSocketPreparationError {
            return preparationError.description
        }
        return L10n.t("WebSocket 错误：\(describe(error))", "WebSocket error: \(describe(error))")
    }

    /// 记一条 WebSocket 请求历史（不存消息全文：`byteCount` / `responsePreview` 都留空；`statusCode` = 握手状态码）。
    private func recordWebSocketHistory(
        request: APIRequest,
        errorMessage: String?,
        environment: APIEnvironment?,
        startedAt: Date
    ) {
        let endedAt = Date()
        let entry = RequestHistoryEntry(
            method: request.method,
            url: request.url,
            request: request,
            finalURL: wsStream?.url,
            environmentID: environment?.id,
            environmentName: environment?.name,
            statusCode: wsStream?.handshakeStatusCode,
            durationMs: endedAt.timeIntervalSince(startedAt) * 1000,
            byteCount: nil,
            errorMessage: errorMessage,
            responsePreview: nil,
            responseContentType: nil
        )
        _ = appendHistory(entry)
    }
}
