import Foundation

/// 入站 WebSocket 消息的载荷形态（后置脚本 / 声明式断言求值用）。
public enum WebSocketInboundPayload: Equatable, Sendable {
    /// 文本消息：`pm.response.text()` / `pm.response.json()` / JSONPath 断言都针对这条消息的文本。
    case text(String)
    /// 二进制消息：**不求值**（界面只留前 64 字节预览，拿不到全文），调用方记为「跳过」。
    case binary(byteCount: Int)

    /// 这条消息能不能跑后置脚本 / 断言（只有文本消息可以）。
    public var isText: Bool {
        if case .text = self { return true }
        return false
    }
}

/// 一条入站 WebSocket 消息跑完「声明式断言 + 后置脚本」的结果（`WebSocketMessageEvaluator.evaluate` 产出）。
///
/// 与 HTTP 的 `ExecutionResult` 同构（断言 / 日志 / 脚本错误 / context·environment 变更），只是没有
/// `preparation` / `response`（消息本身不进历史、不落盘）。
public struct WebSocketMessageEvaluationResult: Equatable, Sendable {
    /// 合并后的断言结果：声明式断言（`APIRequest.assertions` 规则顺序）在前，后置脚本 `assert.*` / `pm.test` 在后。
    public let assertions: [AssertionOutcome]
    /// 后置脚本日志（`console.log`）。
    public let logs: [String]
    /// 后置脚本错误（非 nil 时出错前的日志 / 断言 / 变量变更仍保留）。
    public let error: ScriptErrorInfo?
    /// 后置脚本耗时（毫秒；没写后置脚本时 0）。
    public let durationMs: Double
    /// 应用后置脚本变更后的环境变量表（仅本次连接内有效，不写回项目环境文件）。
    public let environment: [String: String]
    public let environmentMutations: [ScriptVariableMutation]
    /// 应用后置脚本变更后的上下文变量表（`pm.globals` / `context.set`）。
    public let context: [String: String]
    public let contextMutations: [ScriptVariableMutation]

    public init(
        assertions: [AssertionOutcome],
        logs: [String] = [],
        error: ScriptErrorInfo? = nil,
        durationMs: Double = 0,
        environment: [String: String] = [:],
        environmentMutations: [ScriptVariableMutation] = [],
        context: [String: String] = [:],
        contextMutations: [ScriptVariableMutation] = []
    ) {
        self.assertions = assertions
        self.logs = logs
        self.error = error
        self.durationMs = durationMs
        self.environment = environment
        self.environmentMutations = environmentMutations
        self.context = context
        self.contextMutations = contextMutations
    }

    public var passedCount: Int { assertions.filter(\.passed).count }
    public var failedCount: Int { assertions.filter { !$0.passed }.count }
    public var hasFailedAssertions: Bool { assertions.contains { !$0.passed } }
    /// 「断言 2/3 通过」；没有断言时 nil（与 `ExecutionResult.assertionSummary` 文案一致）。
    public var assertionSummary: String? {
        guard !assertions.isEmpty else { return nil }
        return "断言 \(passedCount)/\(assertions.count) 通过"
    }
}

/// WebSocket 的后置脚本 + 声明式断言求值（每条入站**文本**消息各跑一次）。
///
/// 语义（与 `RequestExecution.complete` 对齐，避免两套脚本 / 断言行为）：
/// - **每条文本消息各跑一次**，消息就是这一次的「响应」：`ScriptResponseSnapshot.statusCode` = 握手状态码
///   （101 Switching Protocols；握手失败时不会有消息）、`headers` = 握手响应头、`bodyText` = 这条消息的文本、
///   `durationMs` = 调用方给的消息到达时刻（从开始连接算起的毫秒数）、`bodyByteCount` = 消息完整 UTF-8 字节数。
///   消息文本超过 `limits.responseBodyByteLimit`（默认 64 KB）时只把前缀交给脚本 / 断言（`bodyTruncated = true`，
///   `pm.response.json()` 会抛「已截断」——与 HTTP 一致，避免把 1 MB 的入站消息整块搬进脚本）。
/// - **顺序**：声明式断言（`APIRequest.assertions` 里启用的规则，状态码类断言对握手码求值）→ 后置脚本
///   （`pm.request` = 连接请求快照，`pm.response.text()` / `.json()` / `pm.test` / `assert.*` 与 HTTP 一样）；
/// - **二进制消息不跑**（返回 nil）——只有 64 字节预览，没有可断言的正文；
/// - 没有配置（没有启用的声明式断言、也没有非空后置脚本）→ 返回 nil，不建快照、不跑 JS；
/// - 脚本出错 / 超时（`limits.timeoutMs`，与 HTTP 后置脚本相同的默认 2 秒 + fail-closed 超时保护）只记进
///   `error`，不影响连接；出错前收集的日志 / 断言 / 变量变更保留；
/// - 后置脚本改的 `environment` / `context` 在返回值里，调用方把 `environment` / `context` 喂给下一条消息即可
///   让变量跨消息累积（App 侧就是这样串的）。
///
/// 线程：纯同步函数、只依赖传入参数（每次调用自己建 `JSContext`），可以在后台线程调用。
public enum WebSocketMessageEvaluator {

    /// 这个请求有没有要在 WS 消息上跑的脚本 / 断言（非空后置脚本，或至少一条启用的声明式断言）。
    public static func hasConfiguration(for request: APIRequest) -> Bool {
        if !request.postResponseScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return request.assertions.contains { $0.enabled }
    }

    /// 对一条入站消息跑声明式断言 + 后置脚本。
    ///
    /// - Parameters:
    ///   - request: 这次连接用的有效请求（前置脚本应用后的版本；`postResponseScript` / `assertions` 取自这里）。
    ///   - handshakeStatusCode: 握手响应状态码（正常是 101）。
    ///   - handshakeHeaders: 握手响应头（`pm.response.headers` / 响应头断言用）。
    ///   - payload: 消息载荷；`.binary` 直接返回 nil。
    ///   - elapsedMs: 这条消息到达时距开始连接的毫秒数（`pm.response.responseTime` / `responseTime` 断言用）。
    ///   - environment / context / collectionVariables: 当前变量表（上一条消息脚本的变更由调用方累积后传进来）。
    ///   - credentialProvider: 脚本 `credential(id)` 桥接回调。
    ///   - limits: 脚本限额（超时 / 响应体读取上限 / 日志上限）。
    /// - Returns: 求值结果；消息不求值（二进制 / 没配置）时为 nil。
    public static func evaluate(
        request: APIRequest,
        handshakeStatusCode: Int = 101,
        handshakeHeaders: [String: String] = [:],
        payload: WebSocketInboundPayload,
        elapsedMs: Double = 0,
        environment: [String: String] = [:],
        context: [String: String] = [:],
        collectionVariables: [String: String] = [:],
        credentialProvider: (@Sendable (String) -> String?)? = nil,
        limits: ScriptLimits = .default
    ) -> WebSocketMessageEvaluationResult? {
        guard case .text(let text) = payload else { return nil }
        guard hasConfiguration(for: request) else { return nil }

        let snapshot = ScriptResponseSnapshot(
            statusCode: handshakeStatusCode,
            headers: handshakeHeaders,
            durationMs: max(0, elapsedMs),
            bodyText: prefixText(text, byteLimit: limits.responseBodyByteLimit),
            bodyByteCount: text.utf8.count,
            bodyTruncated: text.utf8.count > max(0, limits.responseBodyByteLimit),
            bodyIsText: true
        )

        var outcomes: [AssertionOutcome] = []
        var logs: [String] = []
        var error: ScriptErrorInfo?
        var durationMs: Double = 0
        var environment = environment
        var context = context
        var environmentMutations: [ScriptVariableMutation] = []
        var contextMutations: [ScriptVariableMutation] = []

        // 与 RequestExecution.complete 相同的顺序：声明式断言在前，后置脚本 assert.* 在后。
        if !request.assertions.isEmpty {
            outcomes.append(contentsOf: AssertionRunner.run(request.assertions, against: snapshot))
        }
        let postScript = request.postResponseScript
        if !postScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let result = ScriptEngine.runPostResponse(
                script: postScript,
                response: snapshot,
                environment: environment,
                context: context,
                collectionVariables: collectionVariables,
                credentialProvider: credentialProvider,
                limits: limits,
                request: ScriptRequest(request)
            )
            logs.append(contentsOf: result.logs)
            outcomes.append(contentsOf: result.assertions)
            environment = result.environment
            context = result.context
            environmentMutations = result.environmentMutations
            contextMutations = result.contextMutations
            error = result.error
            durationMs = result.durationMs
        }

        return WebSocketMessageEvaluationResult(
            assertions: outcomes,
            logs: logs,
            error: error,
            durationMs: durationMs,
            environment: environment,
            environmentMutations: environmentMutations,
            context: context,
            contextMutations: contextMutations
        )
    }

    /// 只取文本前面的字节（不劈开多字节 UTF-8 字符）：`byteLimit <= 0` 时返回空串。
    /// 与 `ScriptResponseSnapshot.readBodyText` 对 `ResponseBody` 前缀的处理同一口径（只留能完整解码的前缀）。
    public static func prefixText(_ text: String, byteLimit: Int) -> String {
        let limit = max(0, byteLimit)
        guard limit > 0 else { return "" }
        guard text.utf8.count > limit else { return text }
        var used = 0
        var end = text.startIndex
        while end < text.endIndex {
            let next = text.index(after: end)
            let bytes = text[end..<next].utf8.count
            if used + bytes > limit { break }
            used += bytes
            end = next
        }
        return String(text[text.startIndex..<end])
    }
}
