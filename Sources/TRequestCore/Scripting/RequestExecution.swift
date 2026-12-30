import Foundation

/// 前置脚本 + 请求准备阶段的产物（同步、没有网络；先跑它就能拿到「要不要发 / 发什么」）。
///
/// 由 `RequestExecution.prepare` 产出，再交给 `HTTPClient.send(_:timeout:...)` 发；
/// 响应回来后用 `RequestExecution.complete(_:response:)` 跑后置脚本与声明式断言。
/// 也可以直接用一站式 `RequestExecution.run(...)`。
///
/// 变量优先级（`{{var}}` 占位符解析，见 `VariableScope`）：
/// **请求级 `request.variables` > context（运行时上下文，脚本 `context.set` 写）> 集合级 > 分组级（由内向外）> 环境变量**；
/// 前置脚本里的 `env.set` 只在本次执行内生效（不写回项目环境文件），也会被占位符解析看到。
///
/// 传了 `inheritance`（`collection.inheritance(forRequestID:)`）时，继承的请求头 / 认证在**前置脚本之前**
/// 就合并进请求（脚本看到并可以改 / 删它们）；合并后的请求和变量解析顺序见 `RequestExecution.prepare`。
public struct ExecutionPreparation: Sendable {
    /// 前置脚本应用后的请求（没有前置脚本就是原请求；传了 `inheritance` 时已合并继承的请求头 / 认证）。
    /// 这是**发送用的有效请求**（值类型副本），不要存回项目文件。后置脚本与声明式断言都以它为准。
    public let request: APIRequest
    /// 变量解析后的最终请求；前置脚本出错中止发送时为 nil。
    public let preparation: RequestPreparation?
    /// 前置脚本错误（非 nil = 中止发送，不抛错——由结果体现）。
    public let abortedBy: ScriptErrorInfo?
    /// 前置脚本日志。
    public let logs: [String]
    /// 前置脚本里的断言结果（通常为空；在前置脚本里误用响应断言会产出失败结果）。
    public let assertions: [AssertionOutcome]
    /// 应用前置脚本 context 变更后的上下文。
    public let context: [String: String]
    public let contextMutations: [ScriptVariableMutation]
    /// 应用前置脚本 env 变更后的环境变量表（仅本次执行生效，不写回项目环境文件）。
    public let environment: [String: String]
    public let environmentMutations: [ScriptVariableMutation]
    /// 集合级变量只读快照（`pm.collectionVariables` 用；`complete` 跑后置脚本时沿用同一份）。
    public var collectionVariables: [String: String] = [:]
    /// 前置脚本耗时（毫秒；没脚本时 0）。
    public let scriptDurationMs: Double
    /// 传给脚本 `credential(id)` 桥接的回调（`complete` 跑后置脚本时会再用一次）。
    let scriptCredentialProvider: (@Sendable (String) -> String?)?

    /// 前置脚本出错、中止发送。
    public var isAborted: Bool { abortedBy != nil }
}

/// 一次请求执行的完整结果：前置 / 后置脚本 + 声明式断言的产物汇总。
///
/// - `assertions` 合并顺序：前置脚本 assert（通常没有）→ 声明式断言（`APIRequest.assertions` 规则顺序）→ 后置脚本 assert；
/// - `context` 是应用完全部 context 变更后的上下文（调用方拿去覆盖运行时上下文并持久化）；
/// - 前置脚本出错时 `aborted == true`、`response == nil`、`preRequestError != nil`。
public struct ExecutionResult: Sendable {
    /// 前置脚本应用后的请求。
    public let request: APIRequest
    /// 变量解析后的最终请求（前置脚本中止时为 nil）。
    public let preparation: RequestPreparation?
    /// HTTP 响应（前置脚本中止时为 nil）。
    public let response: HTTPResponse?
    /// 前置 + 后置脚本日志（按执行顺序拼接）。
    public let scriptLogs: [String]
    /// 前置脚本错误（非 nil = 中止发送、没有响应）。
    public let preRequestError: ScriptErrorInfo?
    /// 后置脚本错误（响应与断言结果仍保留）。
    public let postResponseError: ScriptErrorInfo?
    /// 合并后的断言结果（见类型说明的顺序）。
    public let assertions: [AssertionOutcome]
    /// 应用完全部 context 变更后的上下文。
    public let context: [String: String]
    public let contextMutations: [ScriptVariableMutation]
    /// 应用完全部 env 变更后的环境变量表（仅本次执行；不写回项目）。
    public let environment: [String: String]
    public let environmentMutations: [ScriptVariableMutation]
    /// 是否因为前置脚本出错而中止发送。
    public let aborted: Bool
    public let preRequestDurationMs: Double
    public let postResponseDurationMs: Double

    /// 任一阶段脚本错误（前置优先）。
    public var scriptError: ScriptErrorInfo? { preRequestError ?? postResponseError }
    public var passedCount: Int { assertions.filter(\.passed).count }
    public var failedCount: Int { assertions.filter { !$0.passed }.count }
    public var hasFailedAssertions: Bool { assertions.contains { !$0.passed } }
    /// 「断言 2/3 通过」；没有断言时 nil。
    public var assertionSummary: String? {
        guard !assertions.isEmpty else { return nil }
        return "断言 \(passedCount)/\(assertions.count) 通过"
    }
    /// 有脚本或断言配置 / 产物（界面空状态判断用）。
    public var hasAnyScriptOrAssertion: Bool {
        !scriptLogs.isEmpty || !assertions.isEmpty || scriptError != nil || aborted || postResponseDurationMs > 0
    }
}

/// 请求执行编排（M3 接线）：前置脚本 → 变量解析准备 → 发送（由调用方送）→ 后置脚本 + 声明式断言。
///
/// 错误策略：
/// - **前置脚本出错（语法 / 运行期 / 超时）→ 中止发送**，不抛错，产出 `aborted == true` 的结果（`response == nil`，
///   `preRequestError` 带原因与行号）；出错前的日志 / context 变更 / 断言保留；
/// - 请求准备失败（URL 非法、请求体编码失败）→ `prepare` 直接 `throw`（与 `RequestPreparer.prepare` 一致）；
/// - 后置脚本出错 → 请求已经发出、响应照常返回，`postResponseError` 记录错误，出错前的日志 / 断言 / context 保留；
/// - 网络错误 / 取消 → 由 `HTTPClient.send` 抛出（`run` 原样抛出）。
///
/// 内存：后置脚本与声明式断言共用一份按需读的响应快照——只读响应体前 `limits.responseBodyByteLimit` 字节
/// （默认 64 KB，`ResponseBody.readPrefix`），不整块读进内存；没有脚本也没有启用的断言时连前缀都不读。
public enum RequestExecution {

    // MARK: - 阶段 1：前置脚本 + 请求准备（同步）

    /// 运行前置脚本、合并变量并准备请求（不发网络）。
    ///
    /// 顺序（传了 `inheritance` 时）：
    /// 1. 继承的请求头 / 认证先合并进请求（`inheritance.applying(to:)`）——前置脚本看到的是合并后的请求；
    /// 2. 跑前置脚本（脚本可改 / 删继承来的头，也可改 auth）；
    /// 3. 合并变量表（`VariableScope.mergedContext`：环境变量（含脚本 `env.set`）→ 分组（由外向内）→ 集合 → context → 请求级 `request.variables`）；
    /// 4. `RequestPreparer.prepare` 做变量解析 + 请求头校验（CRLF / 非法头跳过并记 warning）。
    /// 第 4 步不再重复套用继承（否则脚本删掉的继承头会被加回来）。
    ///
    /// - Parameters:
    ///   - environment: 当前环境（只取启用的变量）。
    ///   - context: 当前运行时上下文变量（优先级高于集合 / 分组 / 环境变量，低于请求级 `request.variables`）。
    ///   - inheritance: 请求在集合树里的继承信息（`collection.inheritance(forRequestID:)`）；nil = 不继承（旧行为）。
    ///   - credentials: 凭证来源（`{{cred:<id>}}` 与 `request.auth` 注入）。
    ///   - scriptCredentialProvider: 脚本里 `credential(id)` 的回调（可选）。
    ///   - limits: 脚本限额（超时 / 响应体前缀上限 / 日志上限）。
    ///   - bodyStorageDirectory: 请求体落盘目录（nil = 系统临时目录）。
    ///   - projectDirectory: 项目根目录；给了时 `preparation.externalFilePaths` 只列项目目录外的 multipart 文件（M3）。
    public static func prepare(
        _ request: APIRequest,
        environment: APIEnvironment? = nil,
        context: [String: String] = [:],
        inheritance: RequestInheritance? = nil,
        credentials: CredentialProviding? = nil,
        scriptCredentialProvider: (@Sendable (String) -> String?)? = nil,
        limits: ScriptLimits = .default,
        bodyStorageDirectory: URL? = nil,
        projectDirectory: URL? = nil
    ) throws -> ExecutionPreparation {
        var environmentVariables = environment?.variableContext ?? [:]
        var effectiveContext = context
        // 集合级变量（只读，给 pm.collectionVariables）：当前请求所属集合的启用变量；不继承时为 nil → 空表。
        let collectionVariables = inheritance.map { VariableScope.table(from: $0.collection.variableItems) } ?? [:]
        // 继承的请求头 / 认证先合并进请求：前置脚本看到、也能改（不传 inheritance 就是原请求）。
        let baseRequest = inheritance?.applying(to: request) ?? request
        var workingRequest = baseRequest
        var logs: [String] = []
        var assertions: [AssertionOutcome] = []
        var preError: ScriptErrorInfo?
        var scriptDurationMs: Double = 0
        var contextMutations: [ScriptVariableMutation] = []
        var environmentMutations: [ScriptVariableMutation] = []

        if !request.preRequestScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let result = ScriptEngine.runPreRequest(
                script: request.preRequestScript,
                request: ScriptRequest(baseRequest),
                environment: environmentVariables,
                context: effectiveContext,
                collectionVariables: collectionVariables,
                credentialProvider: scriptCredentialProvider,
                limits: limits
            )
            logs = result.logs
            assertions = result.assertions
            preError = result.error
            scriptDurationMs = result.durationMs
            environmentVariables = result.environment
            effectiveContext = result.context
            contextMutations = result.contextMutations
            environmentMutations = result.environmentMutations
            if result.error == nil {
                // 写回基准是 baseRequest（带继承头 / 继承认证），脚本删掉 / 改掉的继承头不会被还原。
                workingRequest = result.request.applying(to: baseRequest)
            }
        }

        if let preError {
            // 前置脚本出错：中止发送，不准备请求（不读 multipart 文件、不发请求）。
            return ExecutionPreparation(
                request: workingRequest,
                preparation: nil,
                abortedBy: preError,
                logs: logs,
                assertions: assertions,
                context: effectiveContext,
                contextMutations: contextMutations,
                environment: environmentVariables,
                environmentMutations: environmentMutations,
                collectionVariables: collectionVariables,
                scriptDurationMs: scriptDurationMs,
                scriptCredentialProvider: scriptCredentialProvider
            )
        }

        // 变量表：环境变量（含脚本 env.set）→ 分组（由外向内）→ 集合 → context → 请求级 variables。
        // 注意：继承的 headers / auth 已经在上面合并进 workingRequest，这里不再给 RequestPreparer 传 inheritance，
        // 避免脚本删掉的继承头在准备阶段被重新加回来。
        let variables = VariableScope.mergedContext(
            environment: environmentVariables,
            inheritance: inheritance,
            context: effectiveContext,
            requestVariables: workingRequest.variables ?? []
        )
        let preparation = try RequestPreparer.prepare(
            workingRequest,
            variables: variables,
            credentials: credentials,
            bodyStorageDirectory: bodyStorageDirectory,
            projectDirectory: projectDirectory
        )
        return ExecutionPreparation(
            request: workingRequest,
            preparation: preparation,
            abortedBy: nil,
            logs: logs,
            assertions: assertions,
            context: effectiveContext,
            contextMutations: contextMutations,
            environment: environmentVariables,
            environmentMutations: environmentMutations,
            collectionVariables: collectionVariables,
            scriptDurationMs: scriptDurationMs,
            scriptCredentialProvider: scriptCredentialProvider
        )
    }

    // MARK: - 阶段 2：后置脚本 + 声明式断言（同步，响应已到手）

    /// 响应回来后跑声明式断言与后置脚本，产出完整结果。
    ///
    /// 前置脚本已中止（`preparation.isAborted`）时应改用 `abortedResult(_:)`，别调这个。
    public static func complete(
        _ preparation: ExecutionPreparation,
        response: HTTPResponse,
        limits: ScriptLimits = .default
    ) -> ExecutionResult {
        if preparation.isAborted {
            return abortedResult(preparation)
        }
        let request = preparation.request
        var context = preparation.context
        var environment = preparation.environment
        var logs = preparation.logs
        var outcomes = preparation.assertions
        var contextMutations = preparation.contextMutations
        var environmentMutations = preparation.environmentMutations

        let postScript = request.postResponseScript
        let hasPostScript = !postScript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasEnabledRules = request.assertions.contains { $0.enabled }

        var postError: ScriptErrorInfo?
        var postDurationMs: Double = 0

        if hasPostScript || hasEnabledRules {
            // 共用一份按需读的响应快照：只读前 limits.responseBodyByteLimit 字节。
            let snapshot = ScriptResponseSnapshot(response: response, bodyByteLimit: limits.responseBodyByteLimit)
            // 声明式断言按规则顺序在前，后置脚本 assert.* 在后。
            if !request.assertions.isEmpty {
                outcomes.append(contentsOf: AssertionRunner.run(request.assertions, against: snapshot))
            }
            if hasPostScript {
                let result = ScriptEngine.runPostResponse(
                    script: postScript,
                    response: snapshot,
                    environment: environment,
                    context: context,
                    collectionVariables: preparation.collectionVariables,
                    credentialProvider: preparation.scriptCredentialProvider,
                    limits: limits,
                    request: ScriptRequest(request)
                )
                logs.append(contentsOf: result.logs)
                outcomes.append(contentsOf: result.assertions)
                environment = result.environment
                context = result.context
                environmentMutations.append(contentsOf: result.environmentMutations)
                contextMutations.append(contentsOf: result.contextMutations)
                postError = result.error
                postDurationMs = result.durationMs
            }
        }

        return ExecutionResult(
            request: request,
            preparation: preparation.preparation,
            response: response,
            scriptLogs: logs,
            preRequestError: nil,
            postResponseError: postError,
            assertions: outcomes,
            context: context,
            contextMutations: contextMutations,
            environment: environment,
            environmentMutations: environmentMutations,
            aborted: false,
            preRequestDurationMs: preparation.scriptDurationMs,
            postResponseDurationMs: postDurationMs
        )
    }

    /// 前置脚本中止时的结果（没有响应、不发请求）。
    public static func abortedResult(_ preparation: ExecutionPreparation) -> ExecutionResult {
        ExecutionResult(
            request: preparation.request,
            preparation: nil,
            response: nil,
            scriptLogs: preparation.logs,
            preRequestError: preparation.abortedBy,
            postResponseError: nil,
            assertions: preparation.assertions,
            context: preparation.context,
            contextMutations: preparation.contextMutations,
            environment: preparation.environment,
            environmentMutations: preparation.environmentMutations,
            aborted: preparation.abortedBy != nil,
            preRequestDurationMs: preparation.scriptDurationMs,
            postResponseDurationMs: 0
        )
    }

    // MARK: - 一站式入口（prepare → send → complete）

    /// 跑一次完整执行：前置脚本 → 准备 → 发送 → 后置脚本 + 声明式断言。
    ///
    /// 前置脚本出错时不抛错，返回 `aborted == true`、`response == nil` 的结果；
    /// 请求准备失败 / 网络错误 / 取消照常抛出。
    public static func run(
        _ request: APIRequest,
        environment: APIEnvironment? = nil,
        context: [String: String] = [:],
        inheritance: RequestInheritance? = nil,
        credentials: CredentialProviding? = nil,
        scriptCredentialProvider: (@Sendable (String) -> String?)? = nil,
        limits: ScriptLimits = .default,
        client: HTTPClient,
        timeout: TimeInterval = 60,
        redirectPolicy: HTTPRedirectPolicy? = nil,
        uploadProgress: HTTPUploadProgressHandler? = nil,
        progress: HTTPProgressHandler? = nil,
        bodyStorageDirectory: URL? = nil,
        projectDirectory: URL? = nil
    ) async throws -> ExecutionResult {
        let preparation = try prepare(
            request,
            environment: environment,
            context: context,
            inheritance: inheritance,
            credentials: credentials,
            scriptCredentialProvider: scriptCredentialProvider,
            limits: limits,
            bodyStorageDirectory: bodyStorageDirectory,
            projectDirectory: projectDirectory
        )
        if preparation.isAborted {
            return abortedResult(preparation)
        }
        guard let preparedRequest = preparation.preparation else {
            return abortedResult(preparation)
        }
        let response = try await client.send(
            preparedRequest,
            timeout: timeout,
            redirectPolicy: redirectPolicy,
            uploadProgress: uploadProgress,
            progress: progress
        )
        return complete(preparation, response: response, limits: limits)
    }
}
