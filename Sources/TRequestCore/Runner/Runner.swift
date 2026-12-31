import Foundation

/// 批量运行器核心（并发执行 + 统计 + 报告）。
///
/// ## 设计要点
/// - **只做集成测试**（PRD §6）：`TaskGroup` + 固定数量 worker 从共享游标取项，
///   同时在途的请求数 ≤ `configuration.effectiveConcurrency`（默认 4，上限 32）。
/// - **复用现有发送流程**：每项走 `RequestExecution.prepare`（前置脚本 → 变量 / 凭证 / body 准备）
///   → `HTTPClient.send`（响应流式落盘）→ `RequestExecution.complete`（声明式断言 + 后置脚本）。
/// - **结果不存响应体**：`RunnerItemResult` 只留状态码 / 字节数 / 耗时 / 断言摘要 / 错误摘要；
///   `HTTPResponse` / `ExecutionResult` 在项结束时就释放，落盘的响应临时文件随之删除。
/// - **跳过 SSE / WebSocket**：`requestMode == .sse` / `.websocket` 的请求不发（都是长连接 / 流，不适合批量项），
///   记为 `skipped`（`skipReason` 固定文案），不占网络。
/// - **context 隔离**：每项拿一份独立的变量快照（`initialContext` → `configuration.overrides`
///   → 数据行覆盖，后者优先），互不共享；某项脚本写 `context` 的变更只记在该项的
///   `contextMutations` 里，不传给别的项，也不写回项目 state。并发下这就避免了
///   「谁先跑完谁生效」的不确定顺序。需要共享状态请用环境变量或（后续）显式编排。
/// - **数据驱动**：`dataSource` 有 N 行 → 每条请求跑 N 次（N × M 项）；每行 `列名 -> 值`
///   作为 override 变量（`{{列名}}` 自然走 `RequestExecution` 的变量解析，断言期望值里的
///   `{{列名}}` 也会被解析）。`dataSource` 为 nil 时只跑 1 次（用 `configuration.overrides`）；
///   `dataSource` 非 nil 但 0 行时跑 0 项。
/// - **成功定义**（写死，测试按这个验）：
///   1. 请求准备 / 网络 / 超时 / 脚本错误 → 失败；
///   2. 有启用的断言时：断言全过 → 成功（状态码不参与判定）；有断言失败 → 失败；
///   3. 没有任何启用的断言时：状态码在 `successStatusMin...successStatusMax`（默认 200...399）内 → 成功，否则失败。
/// - **取消**：取消承载 `execute` 的 Task → 不再开始新项；在途请求随 `HTTPClient` 的取消处理中止；
///   尚未开始 / 在途中止的项记为 `cancelled`，`report.cancelled == true`，`execute` 正常返回报告（不抛错）。
/// - **stopOnFirstFailure**：某项失败后不再开始新项（在途的照常跑完、结果照记），
///   还没开始的项记为 `skipped`（`skipReason` 固定文案）。
public enum Runner {
    /// SSE 请求在批量运行器里的跳过说明。
    public static let sseSkipReason = "SSE 请求暂不支持批量运行"
    /// WebSocket 请求在批量运行器里的跳过说明（长连接不是一次请求-响应，与 SSE 一样跳过）。
    public static let webSocketSkipReason = "WebSocket 请求暂不支持批量运行"
    /// `stopOnFirstFailure` 后没开始的项的跳过说明。
    public static let stoppedByFailureSkipReason = "前一项失败，已按 stopOnFirstFailure 跳过"
    /// 取消时在途 / 未开始项的说明。
    public static let cancelledMessage = "运行已取消"

    /// 执行一次批量运行（不抛错：失败 / 取消都体现在报告里）。
    ///
    /// - Parameters:
    ///   - requests: 要运行的请求（集合树用 `RunnerRequest.flatten(_:)` 展平）。
    ///   - environment: 环境变量（低优先级；被 override / 数据行覆盖）。
    ///   - configuration: 并发、超时、是否跑脚本 / 断言、阈值等。
    ///   - dataSource: 数据源（nil = 单次迭代）；给了就按行迭代。
    ///   - initialContext: 初始运行时上下文（每次迭代的每项都是它的独立副本）。
    ///   - inheritances: 每请求的集合 / 分组继承信息（`request.id → collection.inheritance(forRequestID:)`）；
    ///     传给 `RequestExecution.prepare(..., inheritance:)`，不传的请求保持旧行为（不继承）。
    ///   - credentials: 凭证来源（每项包一层 `CredentialCache`，同一项内同 id 只解一次）。
    ///   - scriptCredentialProvider: 脚本 `credential(id)` 回调。
    ///   - client: HTTP 客户端（响应落盘目录、重定向策略等由它决定）。
    ///   - projectDirectory: 项目根目录（外部文件告警判定用，透传 `RequestExecution.prepare`）。
    ///   - bodyStorageDirectory: 请求体落盘目录（透传 `RequestExecution.prepare`）。
    ///   - cookieJar: Cookie Jar（透传给每次 `HTTPClient.send(..., cookieJar:)`）。批量运行里所有项**共用同一个 jar**
    ///     （并发安全，`CookieJar` 内部加锁）：前一项响应存的 cookie，后一项对同域名请求会自动带上（与 Postman Runner 一致）。
    ///     nil = 不自动管 Cookie（行为与之前一致）。
    ///   - progress: 每完成一项回调一次（在内部锁内同步调用，见 `RunnerProgress`）。
    public static func execute(
        requests: [RunnerRequest],
        environment: APIEnvironment? = nil,
        configuration: RunnerConfiguration = RunnerConfiguration(),
        dataSource: RunnerDataSource? = nil,
        initialContext: [String: String] = [:],
        inheritances: [UUID: RequestInheritance] = [:],
        credentials: CredentialProviding? = nil,
        scriptCredentialProvider: (@Sendable (String) -> String?)? = nil,
        client: HTTPClient = HTTPClient(),
        projectDirectory: URL? = nil,
        bodyStorageDirectory: URL? = nil,
        cookieJar: CookieJar? = nil,
        progress: (@Sendable (RunnerProgress) -> Void)? = nil
    ) async -> RunnerReport {
        let startedAt = Date()
        let config = configuration
        let requestList = requests

        let iterations: [[String: String]]
        if let dataSource {
            iterations = dataSource.rows
        } else {
            iterations = [[:]]
        }
        let iterationOverrides: [[String: String]] = iterations.map { row in
            var merged = config.overrides
            for (key, value) in row {
                merged[key] = value
            }
            return merged
        }

        let requestCount = requestList.count
        let total = iterationOverrides.count * requestCount
        let state = RunnerState(total: total)

        if total > 0 {
            let workerCount = min(max(1, config.effectiveConcurrency), total)
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<workerCount {
                    group.addTask {
                        await runWorker(
                            state: state,
                            requestList: requestList,
                            requestCount: requestCount,
                            iterationOverrides: iterationOverrides,
                            environment: environment,
                            config: config,
                            initialContext: initialContext,
                            inheritances: inheritances,
                            credentials: credentials,
                            scriptCredentialProvider: scriptCredentialProvider,
                            client: client,
                            projectDirectory: projectDirectory,
                            bodyStorageDirectory: bodyStorageDirectory,
                            cookieJar: cookieJar,
                            progress: progress
                        )
                    }
                }
            }
        }

        var items: [RunnerItemResult] = []
        items.reserveCapacity(total)
        for index in 0..<total {
            if let existing = state.result(at: index) {
                items.append(existing)
            } else {
                // 兜底：worker 全部退出后理论上不会有空位；万一是取消来不及记录，按取消补上。
                let request = requestCount > 0 ? requestList[index % requestCount] : nil
                let iterationIndex = requestCount > 0 ? index / requestCount : 0
                items.append(RunnerFailureFactory.cancelled(index: index, iterationIndex: iterationIndex, request: request, configuration: config))
            }
        }
        let finishedAt = Date()
        let wasCancelled = state.cancelledFlag || Task.isCancelled
        let stats = RunnerStats.compute(items: items, slowestLimit: config.slowestItemLimit)
        return RunnerReport(
            startedAt: startedAt,
            finishedAt: finishedAt,
            cancelled: wasCancelled,
            configuration: config,
            items: items,
            stats: stats
        )
    }

    // MARK: - Worker

    private static func runWorker(
        state: RunnerState,
        requestList: [RunnerRequest],
        requestCount: Int,
        iterationOverrides: [[String: String]],
        environment: APIEnvironment?,
        config: RunnerConfiguration,
        initialContext: [String: String],
        inheritances: [UUID: RequestInheritance],
        credentials: CredentialProviding?,
        scriptCredentialProvider: (@Sendable (String) -> String?)?,
        client: HTTPClient,
        projectDirectory: URL?,
        bodyStorageDirectory: URL?,
        cookieJar: CookieJar?,
        progress: (@Sendable (RunnerProgress) -> Void)?
    ) async {
        while true {
            let decision = state.takeNext()
            switch decision {
            case .done:
                return
            case .skip(let index):
                let iterationIndex = requestCount > 0 ? index / requestCount : 0
                let request = requestCount > 0 ? requestList[index % requestCount] : nil
                let result = RunnerFailureFactory.skipped(
                    index: index,
                    iterationIndex: iterationIndex,
                    request: request,
                    reason: stoppedByFailureSkipReason
                )
                state.record(result, stopOnFirstFailure: config.stopOnFirstFailure, progress: progress)
            case .cancel(let index):
                let iterationIndex = requestCount > 0 ? index / requestCount : 0
                let request = requestCount > 0 ? requestList[index % requestCount] : nil
                let result = RunnerFailureFactory.cancelled(
                    index: index,
                    iterationIndex: iterationIndex,
                    request: request,
                    configuration: config
                )
                state.record(result, stopOnFirstFailure: config.stopOnFirstFailure, progress: progress)
            case .run(let index):
                let iterationIndex = requestCount > 0 ? index / requestCount : 0
                let request = requestCount > 0 ? requestList[index % requestCount] : nil
                guard let request else { return }
                let result: RunnerItemResult
                if request.request.requestMode == .sse || request.request.requestMode == .websocket {
                    result = RunnerFailureFactory.skipped(
                        index: index,
                        iterationIndex: iterationIndex,
                        request: request,
                        reason: request.request.requestMode == .websocket ? webSocketSkipReason : sseSkipReason
                    )
                } else {
                    result = await executeItem(
                        index: index,
                        iterationIndex: iterationIndex,
                        runnerRequest: request,
                        overrides: iterationOverrides[iterationIndex],
                        environment: environment,
                        configuration: config,
                        initialContext: initialContext,
                        inheritance: inheritances[request.id],
                        credentials: credentials,
                        scriptCredentialProvider: scriptCredentialProvider,
                        client: client,
                        projectDirectory: projectDirectory,
                        bodyStorageDirectory: bodyStorageDirectory,
                        cookieJar: cookieJar
                    )
                }
                state.record(result, stopOnFirstFailure: config.stopOnFirstFailure, progress: progress)
            }
        }
    }

    // MARK: - 单条执行

    static func executeItem(
        index: Int,
        iterationIndex: Int,
        runnerRequest: RunnerRequest,
        overrides: [String: String],
        environment: APIEnvironment?,
        configuration: RunnerConfiguration,
        initialContext: [String: String],
        inheritance: RequestInheritance? = nil,
        credentials: CredentialProviding?,
        scriptCredentialProvider: (@Sendable (String) -> String?)?,
        client: HTTPClient,
        projectDirectory: URL?,
        bodyStorageDirectory: URL?,
        cookieJar: CookieJar? = nil
    ) async -> RunnerItemResult {
        if Task.isCancelled {
            return RunnerFailureFactory.cancelled(
                index: index,
                iterationIndex: iterationIndex,
                request: runnerRequest,
                configuration: configuration
            )
        }

        // 关了脚本 / 断言时，在请求副本上清掉对应内容（不改原请求）。
        var workingRequest = runnerRequest.request
        if !configuration.executeScripts {
            workingRequest.preRequestScript = ""
            workingRequest.postResponseScript = ""
        }
        if !configuration.executeAssertions {
            workingRequest.assertions = []
        }

        // 每项独立的变量快照：初始 context 打底，overrides（配置 + 数据行）覆盖。
        var context = initialContext
        for (key, value) in overrides {
            context[key] = value
        }

        let preparation: ExecutionPreparation
        do {
            preparation = try RequestExecution.prepare(
                workingRequest,
                environment: environment,
                context: context,
                inheritance: inheritance,
                credentials: CredentialCache.wrapping(credentials),
                scriptCredentialProvider: scriptCredentialProvider,
                limits: configuration.scriptLimits,
                bodyStorageDirectory: bodyStorageDirectory,
                projectDirectory: projectDirectory
            )
        } catch {
            if Task.isCancelled || error is CancellationError {
                return RunnerFailureFactory.cancelled(
                    index: index,
                    iterationIndex: iterationIndex,
                    request: runnerRequest,
                    configuration: configuration
                )
            }
            return RunnerFailureFactory.make(
                index: index,
                iterationIndex: iterationIndex,
                runnerRequest: runnerRequest,
                status: .failed,
                errorCategory: .preparation,
                errorMessage: RunnerText.truncate("请求准备失败：\(RunnerText.describe(error))", limit: configuration.maxErrorMessageLength)
            )
        }

        if preparation.isAborted {
            let message: String
            if let error = preparation.abortedBy {
                message = "前置脚本中止：\(error.message)"
            } else {
                message = "前置脚本中止"
            }
            return RunnerFailureFactory.make(
                index: index,
                iterationIndex: iterationIndex,
                runnerRequest: runnerRequest,
                status: .failed,
                errorCategory: .script,
                errorMessage: RunnerText.truncate(message, limit: configuration.maxErrorMessageLength),
                assertions: RunnerText.truncateAssertions(preparation.assertions, limit: configuration.maxAssertionMessageLength),
                contextMutations: preparation.contextMutations
            )
        }

        guard let prepared = preparation.preparation else {
            return RunnerFailureFactory.make(
                index: index,
                iterationIndex: iterationIndex,
                runnerRequest: runnerRequest,
                status: .failed,
                errorCategory: .preparation,
                errorMessage: RunnerText.truncate("请求准备失败：没有可发送的请求", limit: configuration.maxErrorMessageLength),
                contextMutations: preparation.contextMutations
            )
        }

        let resolvedURL = HistoryRedaction.maskURL(prepared.url.absoluteString)

        // 请求级覆盖（与单发 `AppModel.startSend` 一致）：
        // - `timeoutOverride`（>0 且有限）优先于 `configuration.perRequestTimeout`；
        // - `redirectPolicyOverride` 没设（nil）时传 nil → 用 `HTTPClient` 自己的默认策略（跟随）。
        // 注意 `HTTPClient.send(_ preparation:)` 不读 `APIRequest` 上的覆盖字段，所以这里必须显式传。
        let effectiveTimeout = workingRequest.effectiveTimeout(default: configuration.perRequestTimeout)
        let effectiveRedirectPolicy = workingRequest.effectiveRedirectPolicy

        let response: HTTPResponse
        do {
            response = try await client.send(
                prepared,
                timeout: effectiveTimeout,
                redirectPolicy: effectiveRedirectPolicy,
                cookieJar: cookieJar
            )
        } catch {
            let classification = RunnerText.classifyTransportError(error)
            if classification.status == .cancelled {
                return RunnerFailureFactory.make(
                    index: index,
                    iterationIndex: iterationIndex,
                    runnerRequest: runnerRequest,
                    url: resolvedURL,
                    status: .cancelled,
                    errorMessage: RunnerText.truncate(classification.message, limit: configuration.maxErrorMessageLength),
                    contextMutations: preparation.contextMutations
                )
            }
            return RunnerFailureFactory.make(
                index: index,
                iterationIndex: iterationIndex,
                runnerRequest: runnerRequest,
                url: resolvedURL,
                status: .failed,
                errorCategory: classification.category,
                errorMessage: RunnerText.truncate(classification.message, limit: configuration.maxErrorMessageLength),
                contextMutations: preparation.contextMutations
            )
        }

        let execution = RequestExecution.complete(preparation, response: response, limits: configuration.scriptLimits)
        let statusCode = response.statusCode
        let durationMs = response.durationMs
        let byteCount = response.byteCount
        let assertions = RunnerText.truncateAssertions(execution.assertions, limit: configuration.maxAssertionMessageLength)
        let scriptError = execution.scriptError
        let failedAssertionCount = execution.failedCount
        let assertionCount = execution.assertions.count
        let firstFailedAssertion = execution.assertions.first { !$0.passed }
        let contextMutations = execution.contextMutations

        let outcomeStatus: RunnerItemStatus
        let category: RunnerErrorCategory?
        var message: String?
        if let scriptError {
            outcomeStatus = .failed
            category = .script
            message = "脚本错误：\(scriptError.message)"
        } else if failedAssertionCount > 0 {
            outcomeStatus = .failed
            category = .assertion
            let detail: String
            if let first = firstFailedAssertion {
                detail = "；首个失败：\(first.name)：\(first.message)"
            } else {
                detail = ""
            }
            message = "断言未通过（\(failedAssertionCount)/\(assertionCount) 项失败）\(detail)"
        } else if assertionCount == 0 && !(configuration.successStatusMin...configuration.successStatusMax).contains(statusCode) {
            outcomeStatus = .failed
            category = .status
            message = "状态码 \(statusCode) 不在成功范围 \(configuration.successStatusMin)–\(configuration.successStatusMax)"
        } else {
            outcomeStatus = .passed
            category = nil
        }

        return RunnerFailureFactory.make(
            index: index,
            iterationIndex: iterationIndex,
            runnerRequest: runnerRequest,
            url: resolvedURL,
            statusCode: statusCode,
            durationMs: durationMs,
            responseByteCount: byteCount,
            status: outcomeStatus,
            errorCategory: category,
            errorMessage: message.map { RunnerText.truncate($0, limit: configuration.maxErrorMessageLength) },
            assertions: assertions,
            contextMutations: contextMutations
        )
    }
}

// MARK: - 共享状态

/// worker 从共享游标取下一项的决策。
enum RunnerTakeDecision {
    case done
    case run(Int)
    case skip(Int)
    case cancel(Int)
}

/// 运行器内部共享状态（锁保护）：游标、结果槽、完成计数、停止 / 取消标志。
final class RunnerState: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int
    private var cursor = 0
    private var completed = 0
    private var results: [RunnerItemResult?]
    private var stopRequested = false
    private var cancelled = false

    init(total: Int) {
        self.total = total
        self.results = Array(repeating: nil, count: total)
    }

    /// 取下一项：取消优先（全部记取消）→ stopOnFirstFailure → 否则正常执行。
    func takeNext() -> RunnerTakeDecision {
        lock.lock()
        defer { lock.unlock() }
        if cursor >= total { return .done }
        let index = cursor
        cursor += 1
        if Task.isCancelled || cancelled {
            cancelled = true
            return .cancel(index)
        }
        if stopRequested {
            return .skip(index)
        }
        return .run(index)
    }

    /// 记录一项结果并回调进度（回调在锁内同步调用，保证顺序与 `completed` 一致）。
    func record(_ result: RunnerItemResult, stopOnFirstFailure: Bool, progress: (@Sendable (RunnerProgress) -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        guard result.index >= 0, result.index < results.count else { return }
        results[result.index] = result
        completed += 1
        if stopOnFirstFailure && result.status == .failed {
            stopRequested = true
        }
        progress?(RunnerProgress(completed: completed, total: total, item: result))
    }

    func result(at index: Int) -> RunnerItemResult? {
        lock.lock()
        defer { lock.unlock() }
        guard index >= 0, index < results.count else { return nil }
        return results[index]
    }

    var cancelledFlag: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

// MARK: - 结果工厂 / 文本工具

enum RunnerFailureFactory {
    static func make(
        index: Int,
        iterationIndex: Int,
        runnerRequest: RunnerRequest,
        url: String? = nil,
        statusCode: Int? = nil,
        durationMs: Double? = nil,
        responseByteCount: Int? = nil,
        status: RunnerItemStatus,
        errorCategory: RunnerErrorCategory? = nil,
        errorMessage: String? = nil,
        skipReason: String? = nil,
        assertions: [AssertionOutcome] = [],
        contextMutations: [ScriptVariableMutation] = []
    ) -> RunnerItemResult {
        RunnerItemResult(
            index: index,
            iterationIndex: iterationIndex,
            requestID: runnerRequest.id,
            requestName: runnerRequest.name,
            method: runnerRequest.request.method,
            url: url ?? HistoryRedaction.maskURL(runnerRequest.request.url),
            statusCode: statusCode,
            durationMs: durationMs,
            responseByteCount: responseByteCount,
            status: status,
            errorCategory: errorCategory,
            errorMessage: errorMessage,
            skipReason: skipReason,
            assertions: assertions,
            contextMutations: contextMutations
        )
    }

    static func skipped(index: Int, iterationIndex: Int, request: RunnerRequest?, reason: String) -> RunnerItemResult {
        guard let request else {
            return placeholder(index: index, iterationIndex: iterationIndex, status: .skipped, skipReason: reason)
        }
        return make(index: index, iterationIndex: iterationIndex, runnerRequest: request, status: .skipped, skipReason: reason)
    }

    static func cancelled(index: Int, iterationIndex: Int, request: RunnerRequest?, configuration: RunnerConfiguration) -> RunnerItemResult {
        let message = RunnerText.truncate(Runner.cancelledMessage, limit: configuration.maxErrorMessageLength)
        guard let request else {
            return placeholder(index: index, iterationIndex: iterationIndex, status: .cancelled, errorMessage: message)
        }
        return make(index: index, iterationIndex: iterationIndex, runnerRequest: request, status: .cancelled, errorMessage: message)
    }

    static func placeholder(index: Int, iterationIndex: Int, status: RunnerItemStatus, errorMessage: String? = nil, skipReason: String? = nil) -> RunnerItemResult {
        RunnerItemResult(
            index: index,
            iterationIndex: iterationIndex,
            requestID: UUID(),
            requestName: "",
            method: .get,
            url: "",
            status: status,
            errorMessage: errorMessage,
            skipReason: skipReason
        )
    }
}

enum RunnerText {
    /// 截断到 `limit` 个字符（超出时以「…」结尾，结果长度 ≤ limit）。
    static func truncate(_ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.count > limit else { return text }
        if limit == 1 { return "…" }
        return String(text.prefix(limit - 1)) + "…"
    }

    static func truncateAssertions(_ outcomes: [AssertionOutcome], limit: Int) -> [AssertionOutcome] {
        outcomes.map { outcome in
            AssertionOutcome(
                name: truncate(outcome.name, limit: limit),
                kind: outcome.kind,
                passed: outcome.passed,
                message: truncate(outcome.message, limit: limit),
                actual: outcome.actual.map { truncate($0, limit: limit) },
                expected: outcome.expected.map { truncate($0, limit: limit) },
                path: outcome.path.map { truncate($0, limit: limit) }
            )
        }
    }

    static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription, !description.isEmpty {
            return description
        }
        return error.localizedDescription
    }

    /// 传输错误分类（超时 / 取消 / 其它网络错误）。
    ///
    /// 「GET 带请求体」被系统网络栈拒绝（-1103）单独翻成人话（`GETBodyLimit.readableMessage`），
    /// 分类仍是 `.network`（不改报告 JSON 的关键字），只是 `errorMessage` 说清原因和出路。
    static func classifyTransportError(_ error: Error) -> (status: RunnerItemStatus, category: RunnerErrorCategory?, message: String) {
        if error is CancellationError {
            return (.cancelled, nil, Runner.cancelledMessage)
        }
        if let guidance = GETBodyLimit.readableMessage(for: error) {
            return (.failed, .network, "请求失败：\(guidance)")
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return (.cancelled, nil, Runner.cancelledMessage)
            case .timedOut:
                return (.failed, .timeout, "请求超时：\(urlError.localizedDescription)")
            default:
                return (.failed, .network, "网络错误：\(urlError.localizedDescription)")
            }
        }
        return (.failed, .network, "请求失败：\(describe(error))")
    }
}
