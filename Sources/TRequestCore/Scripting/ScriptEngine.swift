import Foundation
import JavaScriptCore

/// 脚本阶段。
public enum ScriptPhase: String, Codable, Equatable, Sendable {
    /// 发送前：改请求参数 / 头 / 环境变量 / 上下文。
    case preRequest
    /// 收到响应后：读响应、提取字段写上下文、跑断言。
    case postResponse
}

/// 「执行超时」的底层实现：JavaScriptCore 没有公开超时 API，但系统库导出了
/// `JSContextGroupSetExecutionTimeLimit` / `JSContextGroupClearExecutionTimeLimit` / `JSContextGroupGetGroup`。
/// 这里用 `dlsym` 找符号（找不到就退化成不设超时，`ScriptEngine.supportsExecutionTimeout == false`）。
/// **这是私有 API**：系统升级后符号消失时不崩，只是死循环无法被打断（已在 `ScriptEngine.supportsExecutionTimeout` 暴露出来）。
enum ScriptExecutionLimit {
    typealias SetLimitFunction = @convention(c) (JSContextGroupRef?, Double, UnsafeMutableRawPointer?) -> Void
    typealias ClearLimitFunction = @convention(c) (JSContextGroupRef?) -> Void
    typealias GetGroupFunction = @convention(c) (JSContextRef?) -> JSContextGroupRef?

    private static let symbols: (set: SetLimitFunction, clear: ClearLimitFunction, group: GetGroupFunction)? = {
        guard let handle = dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_NOW) else {
            return nil
        }
        guard let setSymbol = dlsym(handle, "JSContextGroupSetExecutionTimeLimit"),
              let clearSymbol = dlsym(handle, "JSContextGroupClearExecutionTimeLimit"),
              let groupSymbol = dlsym(handle, "JSContextGetGroup") else {
            return nil
        }
        return (
            set: unsafeBitCast(setSymbol, to: SetLimitFunction.self),
            clear: unsafeBitCast(clearSymbol, to: ClearLimitFunction.self),
            group: unsafeBitCast(groupSymbol, to: GetGroupFunction.self)
        )
    }()

    static var isAvailable: Bool { symbols != nil }

    /// 给这个 context 所在的 group 设置执行时间上限（秒）；成功返回 true。
    static func arm(for context: JSContext, seconds: Double) -> Bool {
        guard let symbols, let group = symbols.group(context.jsGlobalContextRef) else { return false }
        symbols.set(group, seconds, nil)
        return true
    }

    /// 清除执行时间上限（脚本正常结束后必须调，否则看门狗线程还会留着）。
    static func disarm(for context: JSContext) {
        guard let symbols, let group = symbols.group(context.jsGlobalContextRef) else { return }
        symbols.clear(group)
    }
}

/// 脚本执行超时保护的可注入抽象（审计 M4）。
///
/// 默认实现 `.system` 包着 `ScriptExecutionLimit`（dlsym 私有符号 `JSContextGroupSetExecutionTimeLimit`）。
/// 单测可以注入「符号不可用 / arm 失败」的假实现，验证引擎 **fail-closed**（拒绝执行脚本而不是无超时地跑）。
public struct ScriptTimeoutEnforcer: @unchecked Sendable {
    /// 当前系统上超时保护是否可用（符号找得到）。
    public let isAvailable: () -> Bool
    /// 给这个 context 设执行时间上限（秒）；成功返回 true。
    public let arm: (JSContext, Double) -> Bool
    /// 清除执行时间上限（脚本正常结束后必须调）。
    public let disarm: (JSContext) -> Void

    public init(
        isAvailable: @escaping () -> Bool,
        arm: @escaping (JSContext, Double) -> Bool,
        disarm: @escaping (JSContext) -> Void
    ) {
        self.isAvailable = isAvailable
        self.arm = arm
        self.disarm = disarm
    }

    /// 系统实现：走 `JavaScriptCore` 的私有超时符号（与 M3 第一版行为一致）。
    public static let system = ScriptTimeoutEnforcer(
        isAvailable: { ScriptExecutionLimit.isAvailable },
        arm: { context, seconds in ScriptExecutionLimit.arm(for: context, seconds: seconds) },
        disarm: { context in ScriptExecutionLimit.disarm(for: context) }
    )

    /// 永远不可用（单测 / 诊断用：验证 fail-closed 分支）。
    public static let unavailable = ScriptTimeoutEnforcer(
        isAvailable: { false },
        arm: { _, _ in false },
        disarm: { _ in }
    )
}

/// JavaScriptCore 脚本引擎（M3 第一版：纯 Core，不接 UI）。
///
/// 安全模型（见 `docs/ARCHITECTURE.md` §3）：
/// - 每次执行新建 `JSVirtualMachine` + `JSContext`，用完即丢，不在多次执行间共享全局对象；
/// - 只注入白名单桥接对象：`request`（仅前置）、`response`（仅后置）、`env`、`context`、`assert`、`console`、`credential`、
///   `require`（仅白名单内置模块 `crypto-js` / `crypto` / `assert` / `url` / `jsonpath` / `querystring`，见 `ScriptStdlib`）；
///   没有 `fetch` / `process` / 文件系统 / 进程 / 网络 / 动态加载；
/// - 宿主 ↔ 脚本只有一个临时注进去的 native 派发函数，预置脚本安装完就 `delete` 掉，不留在全局；
/// - 脚本里能拿到的响应体只是按字节上限读出来的前缀（默认 64 KB），不是整份大响应；
/// - 死循环靠 `JSContextGroupSetExecutionTimeLimit` 打断（默认 2000 ms；符号是否存在见 `supportsExecutionTimeout`）；
/// - 内存上限：JSC 没有公开的堆内存上限 API，只做了日志条数 / 单条长度 / 响应体读取上限的封顶。
public enum ScriptEngine {

    /// 当前系统上能否强制打断死循环（`JSContextGroupSetExecutionTimeLimit` 符号是否可用）。
    public static var supportsExecutionTimeout: Bool { ScriptExecutionLimit.isAvailable }

    static let userScriptURL = URL(string: "trequest-script.js")!
    static let preludeScriptURL = URL(string: "trequest-prelude.js")!

    // MARK: - 前置脚本

    public static func runPreRequest(
        script: String,
        request: ScriptRequest,
        environment: [String: String] = [:],
        context: [String: String] = [:],
        collectionVariables: [String: String] = [:],
        credentialProvider: (@Sendable (String) -> String?)? = nil,
        limits: ScriptLimits = .default,
        timeoutEnforcer: ScriptTimeoutEnforcer = .system
    ) -> PreRequestScriptResult {
        runPreRequest(PreRequestScriptInput(
            script: script,
            request: request,
            environment: environment,
            context: context,
            collectionVariables: collectionVariables,
            credentialProvider: credentialProvider,
            limits: limits,
            timeoutEnforcer: timeoutEnforcer
        ))
    }

    public static func runPreRequest(_ input: PreRequestScriptInput) -> PreRequestScriptResult {
        let session = ScriptSession(
            phase: .preRequest,
            script: input.script,
            limits: input.limits,
            environment: input.environment,
            contextVariables: input.context,
            collectionVariables: input.collectionVariables,
            request: input.request,
            response: nil,
            credentialProvider: input.credentialProvider,
            timeoutEnforcer: input.timeoutEnforcer
        )
        let (error, durationMs) = session.run()
        let finalRequest = session.request ?? input.request
        return PreRequestScriptResult(
            request: finalRequest,
            requestModified: finalRequest != input.request,
            environment: session.environment,
            environmentMutations: session.envMutations,
            context: session.contextVariables,
            contextMutations: session.contextMutations,
            logs: session.logs,
            assertions: session.assertions,
            error: error,
            durationMs: durationMs
        )
    }

    // MARK: - 后置脚本

    public static func runPostResponse(
        script: String,
        response: ScriptResponseSnapshot,
        environment: [String: String] = [:],
        context: [String: String] = [:],
        collectionVariables: [String: String] = [:],
        credentialProvider: (@Sendable (String) -> String?)? = nil,
        limits: ScriptLimits = .default,
        timeoutEnforcer: ScriptTimeoutEnforcer = .system,
        request: ScriptRequest? = nil
    ) -> PostResponseScriptResult {
        runPostResponse(PostResponseScriptInput(
            script: script,
            response: response,
            environment: environment,
            context: context,
            collectionVariables: collectionVariables,
            credentialProvider: credentialProvider,
            limits: limits,
            timeoutEnforcer: timeoutEnforcer,
            request: request
        ))
    }

    /// 直接从 `HTTPResponse` 跑后置脚本：响应体按 `limits.responseBodyByteLimit` 只读前缀。
    public static func runPostResponse(
        script: String,
        response: HTTPResponse,
        environment: [String: String] = [:],
        context: [String: String] = [:],
        collectionVariables: [String: String] = [:],
        credentialProvider: (@Sendable (String) -> String?)? = nil,
        limits: ScriptLimits = .default,
        timeoutEnforcer: ScriptTimeoutEnforcer = .system,
        request: ScriptRequest? = nil
    ) -> PostResponseScriptResult {
        let snapshot = ScriptResponseSnapshot(response: response, bodyByteLimit: limits.responseBodyByteLimit)
        return runPostResponse(
            script: script,
            response: snapshot,
            environment: environment,
            context: context,
            collectionVariables: collectionVariables,
            credentialProvider: credentialProvider,
            limits: limits,
            timeoutEnforcer: timeoutEnforcer,
            request: request
        )
    }

    public static func runPostResponse(_ input: PostResponseScriptInput) -> PostResponseScriptResult {
        let session = ScriptSession(
            phase: .postResponse,
            script: input.script,
            limits: input.limits,
            environment: input.environment,
            contextVariables: input.context,
            collectionVariables: input.collectionVariables,
            request: input.request,
            response: input.response,
            credentialProvider: input.credentialProvider,
            timeoutEnforcer: input.timeoutEnforcer
        )
        let (error, durationMs) = session.run()
        return PostResponseScriptResult(
            environment: session.environment,
            environmentMutations: session.envMutations,
            context: session.contextVariables,
            contextMutations: session.contextMutations,
            logs: session.logs,
            assertions: session.assertions,
            error: error,
            durationMs: durationMs
        )
    }
}

// MARK: - 一次执行

private enum BridgeOutcome {
    case success(JSValue?)
    case failure(String)
}

/// 一次脚本执行的全部状态（单线程、用完即弃）。
final class ScriptSession {
    let phase: ScriptPhase
    let script: String
    let limits: ScriptLimits
    let credentialProvider: (@Sendable (String) -> String?)?
    let timeoutEnforcer: ScriptTimeoutEnforcer
    var request: ScriptRequest?
    let response: ScriptResponseSnapshot?
    var environment: [String: String]
    var envMutations: [ScriptVariableMutation] = []
    var contextVariables: [String: String]
    var contextMutations: [ScriptVariableMutation] = []
    /// 集合级变量（只读快照；`pm.collectionVariables.get / has` 用，脚本改不了集合变量）。
    let collectionVariables: [String: String]
    var logs: [String] = []
    var assertions: [AssertionOutcome] = []

    private var logsOverflowed = false
    private var logTotalOverflowed = false
    private var loggedCharacters = 0
    private var virtualMachine: JSVirtualMachine?
    private var jsContext: JSContext?
    private var evaluator: AssertionEvaluator?

    init(
        phase: ScriptPhase,
        script: String,
        limits: ScriptLimits,
        environment: [String: String],
        contextVariables: [String: String],
        collectionVariables: [String: String] = [:],
        request: ScriptRequest?,
        response: ScriptResponseSnapshot?,
        credentialProvider: (@Sendable (String) -> String?)?,
        timeoutEnforcer: ScriptTimeoutEnforcer
    ) {
        self.phase = phase
        self.script = script
        self.limits = limits
        self.environment = environment
        self.contextVariables = contextVariables
        self.collectionVariables = collectionVariables
        self.request = request
        self.response = response
        self.credentialProvider = credentialProvider
        self.timeoutEnforcer = timeoutEnforcer
        if let response {
            self.evaluator = AssertionEvaluator(snapshot: response)
        }
    }

    /// 跑脚本，返回（错误信息，耗时毫秒）。即使出错，出错前的状态改动也都留在 session 里。
    func run() -> (error: ScriptErrorInfo?, durationMs: Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        if script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (nil, 0)
        }

        // M4：脚本源码长度上限（默认 200_000 字符）——超长脚本直接拒绝执行，不建 JS 上下文。
        if limits.maxScriptCharacters > 0 {
            let characterCount = script.unicodeScalars.count
            if characterCount > limits.maxScriptCharacters {
                return (
                    ScriptErrorInfo(
                        kind: .runtime,
                        message: "脚本过长（\(characterCount) 字符，上限 \(limits.maxScriptCharacters) 字符），已拒绝执行"
                    ),
                    elapsedMilliseconds(since: start)
                )
            }
        }

        // M4：fail-closed —— 需要超时保护但系统拿不到超时符号时**拒绝执行**，
        // 绝不静默退化成「无超时地跑」（否则 `while(true){}` 会把发送线程永久卡住）。
        let timeoutSeconds = Double(limits.timeoutMs) / 1000.0
        if timeoutSeconds > 0, limits.requireTimeoutEnforcement, !timeoutEnforcer.isAvailable() {
            return (
                ScriptErrorInfo(
                    kind: .runtime,
                    message: "当前系统不支持脚本超时保护（JavaScriptCore 的执行超时接口不可用），已拒绝执行脚本；"
                        + "如确需在无超时保护下运行，请把 ScriptLimits.requireTimeoutEnforcement 设为 false"
                ),
                elapsedMilliseconds(since: start)
            )
        }

        let machine = JSVirtualMachine()
        virtualMachine = machine
        guard let context = JSContext(virtualMachine: machine) else {
            return (
                ScriptErrorInfo(kind: .runtime, message: "无法创建脚本沙箱（JavaScriptCore 上下文创建失败）"),
                elapsedMilliseconds(since: start)
            )
        }
        jsContext = context

        if let installError = installPrelude(into: context) {
            return (installError, elapsedMilliseconds(since: start))
        }

        let armed = timeoutSeconds > 0 ? timeoutEnforcer.arm(context, timeoutSeconds) : false
        if timeoutSeconds > 0, limits.requireTimeoutEnforcement, !armed {
            return (
                ScriptErrorInfo(
                    kind: .runtime,
                    message: "无法启用脚本超时保护（设置执行超时上限失败），已拒绝执行脚本"
                ),
                elapsedMilliseconds(since: start)
            )
        }
        _ = context.evaluateScript(script, withSourceURL: ScriptEngine.userScriptURL)
        if armed {
            timeoutEnforcer.disarm(context)
        }

        let error: ScriptErrorInfo?
        if let exception = context.exception {
            error = errorInfo(from: exception)
        } else {
            error = nil
        }
        return (error, elapsedMilliseconds(since: start))
    }

    private func elapsedMilliseconds(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
    }

    // MARK: - 预置脚本与桥接

    private func installPrelude(into context: JSContext) -> ScriptErrorInfo? {
        let block: @convention(block) (JSValue, JSValue) -> JSValue = { [weak self] opValue, argsValue in
            guard let self else { return JSValue(undefinedIn: nil) }
            return self.handleNativeCall(op: opValue, arguments: argsValue)
        }
        context.setObject(unsafeBitCast(block, to: AnyObject.self), forKeyedSubscript: "__trequestNativeCall" as NSString)
        let nativeFunction = context.evaluateScript("__trequestNativeCall", withSourceURL: ScriptEngine.preludeScriptURL)
        guard context.exception == nil, let nativeFunction else {
            return ScriptErrorInfo(kind: .runtime, message: "脚本沙箱初始化失败（无法注入桥接函数）")
        }
        _ = context.evaluateScript("delete globalThis.__trequestNativeCall", withSourceURL: ScriptEngine.preludeScriptURL)
        guard context.exception == nil,
              let installer = context.evaluateScript(Self.preludeSource, withSourceURL: ScriptEngine.preludeScriptURL) else {
            return ScriptErrorInfo(kind: .runtime, message: "脚本沙箱初始化失败（预置脚本无法载入）")
        }
        // 前置脚本才暴露全局 `request`；`pm.request` 只要拿到了请求快照就给（后置脚本也可用，只读为主）。
        let withRequest: JSValue = JSValue(bool: phase == .preRequest && request != nil, in: context)
        let withResponse: JSValue = JSValue(bool: response != nil, in: context)
        let withPmRequest: JSValue = JSValue(bool: request != nil, in: context)
        installer.call(withArguments: [nativeFunction, withRequest, withResponse, withPmRequest])
        if let exception = context.exception {
            return ScriptErrorInfo(
                kind: .runtime,
                message: "脚本沙箱初始化失败：\(exception.toString() ?? "未知错误")"
            )
        }
        return nil
    }

    private func handleNativeCall(op opValue: JSValue, arguments argsValue: JSValue) -> JSValue {
        guard let context = jsContext else { return JSValue(undefinedIn: nil) }
        let result: JSValue = JSValue(newObjectIn: context)
        let op = opValue.toString() ?? ""
        switch perform(op: op, arguments: argsValue) {
        case .success(let value):
            result.setObject(JSValue(bool: true, in: context), forKeyedSubscript: "ok" as NSString)
            let payload: JSValue = value ?? JSValue(undefinedIn: context)
            result.setObject(payload, forKeyedSubscript: "value" as NSString)
        case .failure(let message):
            result.setObject(JSValue(bool: false, in: context), forKeyedSubscript: "ok" as NSString)
            result.setObject(message, forKeyedSubscript: "error" as NSString)
        }
        return result
    }

    // MARK: - 错误转换

    private func errorInfo(from exception: JSValue) -> ScriptErrorInfo {
        let raw = exception.toString() ?? "未知错误"
        if raw.contains("JavaScript execution terminated") {
            let limitText = limits.timeoutMs > 0 ? "（超过 \(limits.timeoutMs) 毫秒）" : ""
            return ScriptErrorInfo(kind: .timeout, message: "脚本执行超时\(limitText)", detail: raw)
        }
        let isHostError = exception.isObject && exception.objectForKeyedSubscript("hostError")?.toBool() == true
        if isHostError {
            let message = exception.objectForKeyedSubscript("message")?.toString() ?? raw
            let line = Int(exception.objectForKeyedSubscript("userLine")?.toInt32() ?? 0)
            let column = Int(exception.objectForKeyedSubscript("userColumn")?.toInt32() ?? 0)
            let lineText = line > 0 ? "（第 \(line) 行）" : ""
            return ScriptErrorInfo(
                kind: .runtime,
                message: "脚本执行出错\(lineText)：\(message)",
                detail: raw,
                line: line > 0 ? line : nil,
                column: column > 0 ? column : nil
            )
        }
        let line = Int(exception.objectForKeyedSubscript("line")?.toInt32() ?? 0)
        let column = Int(exception.objectForKeyedSubscript("column")?.toInt32() ?? 0)
        let isSyntax = raw.hasPrefix("SyntaxError")
        let lineText = line > 0 ? "（第 \(line) 行）" : ""
        return ScriptErrorInfo(
            kind: isSyntax ? .syntax : .runtime,
            message: "\(isSyntax ? "脚本语法错误" : "脚本运行出错")\(lineText)：\(raw)",
            detail: raw,
            line: line > 0 ? line : nil,
            column: column > 0 ? column : nil
        )
    }

    // MARK: - 桥接参数 / 返回值

    private func stringArgument(_ args: JSValue, _ index: Int) -> String? {
        guard let value = args.atIndex(index), !value.isUndefined, !value.isNull else { return nil }
        return value.toString()
    }

    private func boolArgument(_ args: JSValue, _ index: Int) -> Bool {
        args.atIndex(index)?.toBool() ?? false
    }

    private func numberArgument(_ args: JSValue, _ index: Int) -> Double? {
        guard let value = args.atIndex(index), value.isNumber else { return nil }
        return value.toDouble()
    }

    private func pairsArgument(_ args: JSValue, _ index: Int) -> [(String, String)]? {
        guard let array = args.atIndex(index), array.isArray else { return nil }
        let count = Int(array.forProperty("length")?.toInt32() ?? 0)
        var pairs: [(String, String)] = []
        for i in 0..<count {
            guard let pair = array.atIndex(i), pair.isArray,
                  let name = pair.atIndex(0)?.toString(),
                  let value = pair.atIndex(1)?.toString() else {
                return nil
            }
            pairs.append((name, value))
        }
        return pairs
    }

    private func jsString(_ value: String?) -> JSValue {
        guard let context = jsContext else { return JSValue(undefinedIn: nil) }
        if let value {
            let string: JSValue = JSValue(object: value as NSString, in: context)
            return string
        }
        return JSValue(nullIn: context)
    }

    private func jsBool(_ value: Bool) -> JSValue {
        guard let context = jsContext else { return JSValue(undefinedIn: nil) }
        return JSValue(bool: value, in: context)
    }

    private func jsNumber(_ value: Double) -> JSValue {
        guard let context = jsContext else { return JSValue(undefinedIn: nil) }
        return JSValue(double: value, in: context)
    }

    private func jsObject(_ dictionary: [String: String]) -> JSValue {
        guard let context = jsContext else { return JSValue(undefinedIn: nil) }
        let object: JSValue = JSValue(newObjectIn: context)
        for (key, value) in dictionary {
            guard let string = JSValue(object: value as NSString, in: context) else { continue }
            object.setObject(string, forKeyedSubscript: key as NSString)
        }
        return object
    }

    private func jsArray(_ strings: [String]) -> JSValue {
        guard let context = jsContext else { return JSValue(undefinedIn: nil) }
        let array: JSValue = JSValue(newArrayIn: context)
        for (index, value) in strings.enumerated() {
            guard let string = JSValue(object: value as NSString, in: context) else { continue }
            array.setObject(string, atIndexedSubscript: index)
        }
        return array
    }

    // MARK: - 日志

    private func appendLogEntry(_ text: String) {
        let maxEntries = max(limits.maxLogEntries, 0)
        if logs.count >= maxEntries {
            if !logsOverflowed {
                logsOverflowed = true
                logs.append("[日志过多，后续条目已省略]")
            }
            return
        }
        let entry = truncatedLog(text)
        // 全部日志字符总和上限（防止大量中等长度日志把内存 / 界面撑爆）。
        let maxTotal = limits.maxLogTotalCharacters
        if maxTotal > 0, loggedCharacters + entry.count > maxTotal {
            if !logTotalOverflowed {
                logTotalOverflowed = true
                logs.append("[日志总长度已达上限（\(maxTotal) 字符），后续日志已省略]")
            }
            return
        }
        loggedCharacters += entry.count
        logs.append(entry)
    }

    private func truncatedLog(_ text: String) -> String {
        let maxCharacters = max(limits.maxLogCharacters, 0)
        guard maxCharacters > 0 else { return "" }
        guard text.count > maxCharacters else { return text }
        return String(text.prefix(maxCharacters)) + "…（已截断）"
    }

    // MARK: - 断言登记

    @discardableResult
    private func record(_ outcome: AssertionOutcome) -> Bool {
        assertions.append(outcome)
        return outcome.passed
    }

    @discardableResult
    private func recordPhaseMisuse(kind: AssertionKind, name: String, action: String) -> Bool {
        record(AssertionOutcome(
            name: name,
            kind: kind,
            passed: false,
            message: "当前脚本阶段没有响应，无法执行 \(action)（响应断言只能写在响应后置脚本里）"
        ))
    }

    // MARK: - 原生调用派发

    private func perform(op: String, arguments args: JSValue) -> BridgeOutcome {
        switch op {
        // MARK: console
        case "console.log":
            appendLogEntry(stringArgument(args, 0) ?? "")
            return .success(nil)

        // MARK: request
        case "request.getMethod":
            return .success(jsString(request?.method))
        case "request.setMethod":
            guard var editable = request else { return .failure("当前脚本阶段不能修改请求") }
            guard let raw = stringArgument(args, 0) else { return .failure("HTTP 方法必须是字符串") }
            let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !normalized.isEmpty else { return .failure("HTTP 方法不能为空") }
            guard HTTPMethod(rawValue: normalized) != nil else {
                return .failure("不支持的 HTTP 方法「\(raw)」（支持 GET / POST / PUT / PATCH / DELETE / HEAD / OPTIONS）")
            }
            editable.method = normalized
            request = editable
            return .success(nil)
        case "request.getUrl":
            return .success(jsString(request?.url))
        case "request.setUrl":
            guard var editable = request else { return .failure("当前脚本阶段不能修改请求") }
            guard let raw = stringArgument(args, 0) else { return .failure("URL 必须是字符串") }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .failure("URL 不能为空") }
            editable.url = trimmed
            request = editable
            return .success(nil)
        case "request.getBody":
            return .success(jsString(request?.body ?? ""))
        case "request.isBodyEditable":
            return .success(jsBool(request?.bodyEditable ?? false))
        case "request.setBody":
            guard var editable = request else { return .failure("当前脚本阶段不能修改请求") }
            guard editable.bodyEditable else {
                return .failure("该请求体类型不支持在脚本里修改 body（只有 raw 文本或无请求体能改）")
            }
            guard let value = stringArgument(args, 0) else { return .failure("body 必须是字符串") }
            editable.body = value
            request = editable
            return .success(nil)
        case "request.getHeader":
            guard let name = stringArgument(args, 0) else { return .failure("请求头名称必须是字符串") }
            let value = request?.headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
            return .success(jsString(value))
        case "request.hasHeader":
            guard let name = stringArgument(args, 0) else { return .failure("请求头名称必须是字符串") }
            let exists = request?.headers.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } ?? false
            return .success(jsBool(exists))
        case "request.setHeader":
            guard var editable = request else { return .failure("当前脚本阶段不能修改请求") }
            let name = (stringArgument(args, 0) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let value = stringArgument(args, 1) ?? ""
            if let issue = Self.headerIssue(name: name, value: value) { return .failure(issue) }
            if let index = editable.headers.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                editable.headers[index] = ScriptHeader(name: name, value: value)
                var cursor = editable.headers.count - 1
                while cursor > index {
                    if editable.headers[cursor].name.caseInsensitiveCompare(name) == .orderedSame {
                        editable.headers.remove(at: cursor)
                    }
                    cursor -= 1
                }
            } else {
                editable.headers.append(ScriptHeader(name: name, value: value))
            }
            request = editable
            return .success(nil)
        case "request.removeHeader":
            guard var editable = request else { return .failure("当前脚本阶段不能修改请求") }
            let name = stringArgument(args, 0) ?? ""
            let before = editable.headers.count
            editable.headers.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            request = editable
            return .success(jsBool(editable.headers.count != before))
        case "request.getHeaders":
            var dictionary: [String: String] = [:]
            for header in request?.headers ?? [] {
                dictionary[header.name] = header.value
            }
            return .success(jsObject(dictionary))
        case "request.setHeaders":
            guard var editable = request else { return .failure("当前脚本阶段不能修改请求") }
            guard let pairs = pairsArgument(args, 0) else { return .failure("request.headers 必须是键值对对象") }
            var headers: [ScriptHeader] = []
            for (rawName, value) in pairs {
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let issue = Self.headerIssue(name: name, value: value) { return .failure(issue) }
                headers.append(ScriptHeader(name: name, value: value))
            }
            editable.headers = headers
            request = editable
            return .success(nil)
        case "request.getQueryParameter":
            guard let name = stringArgument(args, 0) else { return .failure("query 参数名必须是字符串") }
            let value = request?.queryItems.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
            return .success(jsString(value))
        case "request.hasQueryParameter":
            guard let name = stringArgument(args, 0) else { return .failure("query 参数名必须是字符串") }
            let exists = request?.queryItems.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } ?? false
            return .success(jsBool(exists))
        case "request.setQueryParameter":
            guard var editable = request else { return .failure("当前脚本阶段不能修改请求") }
            let name = (stringArgument(args, 0) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let value = stringArgument(args, 1) ?? ""
            guard !name.isEmpty else { return .failure("query 参数名不能为空") }
            if let index = editable.queryItems.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                editable.queryItems[index] = ScriptHeader(name: name, value: value)
                var cursor = editable.queryItems.count - 1
                while cursor > index {
                    if editable.queryItems[cursor].name.caseInsensitiveCompare(name) == .orderedSame {
                        editable.queryItems.remove(at: cursor)
                    }
                    cursor -= 1
                }
            } else {
                editable.queryItems.append(ScriptHeader(name: name, value: value))
            }
            request = editable
            return .success(nil)
        case "request.removeQueryParameter":
            guard var editable = request else { return .failure("当前脚本阶段不能修改请求") }
            let name = stringArgument(args, 0) ?? ""
            let before = editable.queryItems.count
            editable.queryItems.removeAll { $0.name.caseInsensitiveCompare(name) == .orderedSame }
            request = editable
            return .success(jsBool(editable.queryItems.count != before))
        case "request.getQueryItems":
            var dictionary: [String: String] = [:]
            for item in request?.queryItems ?? [] {
                dictionary[item.name] = item.value
            }
            return .success(jsObject(dictionary))
        case "request.setQueryItems":
            guard var editable = request else { return .failure("当前脚本阶段不能修改请求") }
            guard let pairs = pairsArgument(args, 0) else { return .failure("request.query 必须是键值对对象") }
            var items: [ScriptHeader] = []
            for (rawName, value) in pairs {
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return .failure("query 参数名不能为空") }
                items.append(ScriptHeader(name: name, value: value))
            }
            editable.queryItems = items
            request = editable
            return .success(nil)

        // MARK: env / context
        case "env.get":
            return .success(jsString(lookup(stringArgument(args, 0), in: environment)))
        case "env.has":
            return .success(jsBool(lookup(stringArgument(args, 0), in: environment) != nil))
        case "env.keys":
            return .success(jsArray(environment.keys.sorted()))
        case "env.all":
            return .success(jsObject(environment))
        case "env.set":
            return setVariable(args: args, into: &environment, mutations: &envMutations, kindLabel: "环境变量")
        case "env.unset":
            return unsetVariable(args: args, from: &environment, mutations: &envMutations)
        case "context.get":
            return .success(jsString(lookup(stringArgument(args, 0), in: contextVariables)))
        case "context.has":
            return .success(jsBool(lookup(stringArgument(args, 0), in: contextVariables) != nil))
        case "context.keys":
            return .success(jsArray(contextVariables.keys.sorted()))
        case "context.all":
            return .success(jsObject(contextVariables))
        case "context.set":
            return setVariable(args: args, into: &contextVariables, mutations: &contextMutations, kindLabel: "上下文变量")
        case "context.unset":
            return unsetVariable(args: args, from: &contextVariables, mutations: &contextMutations)

        // MARK: 集合变量（只读：pm.collectionVariables 读集合级变量；没有写入操作，脚本改不了项目集合）
        case "collection.get":
            return .success(jsString(lookup(stringArgument(args, 0), in: collectionVariables)))
        case "collection.has":
            return .success(jsBool(lookup(stringArgument(args, 0), in: collectionVariables) != nil))
        case "collection.keys":
            return .success(jsArray(collectionVariables.keys.sorted()))

        // MARK: assert
        case "assert.status":
            let provided = boolArgument(args, 0)
            let expectedText = stringArgument(args, 1)
            guard let evaluator else {
                let kind: AssertionKind = provided ? .statusEquals : .statusIsOk
                recordPhaseMisuse(kind: kind, name: "status", action: "assert.status")
                return .success(jsBool(false))
            }
            if provided {
                guard let expected = Self.integerValue(fromJSONText: expectedText ?? "") else {
                    return .failure("assert.status 的期望值必须是整数状态码")
                }
                return .success(jsBool(record(evaluator.statusEquals(expected: expected, name: "status"))))
            }
            return .success(jsBool(record(evaluator.statusIsOk(name: "status"))))
        case "assert.isOk":
            guard let evaluator else {
                recordPhaseMisuse(kind: .statusIsOk, name: "isOk", action: "assert.isOk")
                return .success(jsBool(false))
            }
            return .success(jsBool(record(evaluator.statusIsOk(name: "isOk"))))
        case "assert.jsonPath":
            let path = stringArgument(args, 0) ?? ""
            guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure("assert.jsonPath 的 path 不能为空")
            }
            let provided = boolArgument(args, 1)
            let expectedText = stringArgument(args, 2)
            let label = "jsonPath(\(path))"
            guard let evaluator else {
                let kind: AssertionKind = provided ? .jsonPathEquals : .jsonPathExists
                recordPhaseMisuse(kind: kind, name: label, action: "assert.jsonPath")
                return .success(jsBool(false))
            }
            var expected: JSONPathValue?
            if provided {
                guard let text = expectedText, let parsed = JSONPathValue.parse(text) else {
                    return .failure("assert.jsonPath 的期望值无法解析为 JSON")
                }
                expected = parsed
            }
            return .success(jsBool(record(evaluator.jsonPath(path: path, expected: expected, name: label))))
        case "assert.responseTime":
            guard let maxMs = numberArgument(args, 0), maxMs.isFinite, maxMs > 0 else {
                return .failure("assert.responseTime 的阈值必须是大于 0 的毫秒数")
            }
            guard let evaluator else {
                recordPhaseMisuse(kind: .responseTime, name: "responseTime", action: "assert.responseTime")
                return .success(jsBool(false))
            }
            return .success(jsBool(record(evaluator.responseTime(maxMs: maxMs, name: "responseTime"))))
        case "assert.header":
            let headerName = (stringArgument(args, 0) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !headerName.isEmpty else { return .failure("assert.header 的响应头名称不能为空") }
            let provided = boolArgument(args, 1)
            let expectedText = stringArgument(args, 2)
            let label = "header(\(headerName))"
            guard let evaluator else {
                let kind: AssertionKind = provided ? .headerEquals : .headerExists
                recordPhaseMisuse(kind: kind, name: label, action: "assert.header")
                return .success(jsBool(false))
            }
            var expected: String?
            if provided {
                expected = Self.stringValue(fromJSONText: expectedText ?? "")
            }
            return .success(jsBool(record(evaluator.header(name: headerName, expected: expected, name: label))))
        case "assert.bodyContains":
            guard let text = stringArgument(args, 0), !text.isEmpty else {
                return .failure("assert.bodyContains 的文本不能为空")
            }
            let label = "bodyContains(\(Self.shortened(text)))"
            guard let evaluator else {
                recordPhaseMisuse(kind: .bodyContains, name: label, action: "assert.bodyContains")
                return .success(jsBool(false))
            }
            return .success(jsBool(record(evaluator.bodyContains(text: text, name: label))))
        case "assert.fail":
            let message = stringArgument(args, 0) ?? ""
            record(AssertionEvaluator.failure(message: message, name: "fail"))
            return .success(jsBool(false))
        case "assert.record":
            // pm.* 垫片专用：登记一条带自定义名字 / 原文的断言结果（名字 200 字符、消息 / 实际 / 期望 500 字符封顶）。
            let rawName = (stringArgument(args, 0) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName.isEmpty ? "pm" : Self.clamped(rawName, limit: 200)
            let passed = boolArgument(args, 1)
            let rawKind = (stringArgument(args, 5) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let kind = AssertionKind(rawValue: rawKind.isEmpty ? "pmTest" : rawKind)
            record(AssertionOutcome(
                name: name,
                kind: kind,
                passed: passed,
                message: Self.clamped(stringArgument(args, 2) ?? "", limit: 500),
                actual: stringArgument(args, 3).map { Self.clamped($0, limit: 500) },
                expected: stringArgument(args, 4).map { Self.clamped($0, limit: 500) }
            ))
            return .success(jsBool(passed))

        // MARK: credential
        case "credential.resolve":
            let id = (stringArgument(args, 0) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return .success(jsString(nil)) }
            return .success(jsString(credentialProvider?(id)))

        // MARK: stdlib（require 内置模块的运算桥，见 ScriptStdlib）
        case "crypto.digest":
            guard let algorithm = stringArgument(args, 0), let hexInput = stringArgument(args, 1) else {
                return .failure("crypto.digest 需要算法名与输入")
            }
            do {
                let data = try ScriptStdlib.decodeHexInput(hexInput, label: "输入")
                return .success(jsString(try ScriptStdlib.digestHex(algorithm: algorithm, data: data)))
            } catch {
                return .failure(ScriptStdlib.describe(error))
            }
        case "crypto.hmac":
            guard let algorithm = stringArgument(args, 0),
                  let hexKey = stringArgument(args, 1),
                  let hexInput = stringArgument(args, 2) else {
                return .failure("crypto.hmac 需要算法名、密钥与输入")
            }
            do {
                let key = try ScriptStdlib.decodeHexInput(hexKey, label: "密钥")
                let data = try ScriptStdlib.decodeHexInput(hexInput, label: "输入")
                return .success(jsString(try ScriptStdlib.hmacHex(algorithm: algorithm, key: key, data: data)))
            } catch {
                return .failure(ScriptStdlib.describe(error))
            }
        // 文本输入通道（UTF-8 字符串）：JS 侧不逐字节编码 / 不转 hex，直接把字符串传过来由原生转 UTF-8 字节
        //（第 3 / 第 4 个参数是错误文案里的标签，如「输入」「message」）。
        case "crypto.digestText":
            guard let algorithm = stringArgument(args, 0), let text = stringArgument(args, 1) else {
                return .failure("crypto.digest 需要算法名与输入")
            }
            do {
                let data = try ScriptStdlib.utf8Input(text, label: stringArgument(args, 2) ?? "输入")
                return .success(jsString(try ScriptStdlib.digestHex(algorithm: algorithm, data: data)))
            } catch {
                return .failure(ScriptStdlib.describe(error))
            }
        case "crypto.hmacText":
            guard let algorithm = stringArgument(args, 0),
                  let keyHex = stringArgument(args, 1),
                  let text = stringArgument(args, 2) else {
                return .failure("crypto.hmac 需要算法名、密钥与输入")
            }
            do {
                let key = try ScriptStdlib.decodeHexInput(keyHex, label: "密钥")
                let data = try ScriptStdlib.utf8Input(text, label: stringArgument(args, 3) ?? "输入")
                return .success(jsString(try ScriptStdlib.hmacHex(algorithm: algorithm, key: key, data: data)))
            } catch {
                return .failure(ScriptStdlib.describe(error))
            }
        case "crypto.randomBytes":
            guard let rawCount = numberArgument(args, 0), rawCount.isFinite, rawCount >= 0,
                  rawCount <= Double(ScriptStdlib.maxRandomBytes), rawCount == rawCount.rounded() else {
                return .failure("randomBytes 的字节数必须是 0–\(ScriptStdlib.maxRandomBytes) 的整数")
            }
            do {
                return .success(jsString(try ScriptStdlib.randomHex(count: Int(rawCount))))
            } catch {
                return .failure(ScriptStdlib.describe(error))
            }
        case "crypto.randomUUID":
            return .success(jsString(ScriptStdlib.randomUUID()))
        case "url.parse":
            guard let raw = stringArgument(args, 0) else { return .failure("url.parse 需要传入 URL 字符串") }
            do {
                return .success(jsString(try ScriptStdlib.urlParseJSON(raw)))
            } catch {
                return .failure(ScriptStdlib.describe(error))
            }
        case "url.resolve":
            guard let base = stringArgument(args, 0), let relative = stringArgument(args, 1) else {
                return .failure("url.resolve 需要基准 URL 与相对 URL")
            }
            do {
                return .success(jsString(try ScriptStdlib.urlResolve(base: base, relative: relative)))
            } catch {
                return .failure(ScriptStdlib.describe(error))
            }
        case "jsonpath.query":
            guard let jsonText = stringArgument(args, 0), let path = stringArgument(args, 1) else {
                return .failure("jsonpath.query 需要 JSON 文本与路径")
            }
            do {
                return .success(jsString(try ScriptStdlib.jsonPathQueryJSON(jsonText: jsonText, path: path)))
            } catch {
                return .failure(ScriptStdlib.describe(error))
            }

        // MARK: response
        case "response.getStatus":
            return .success(jsNumber(Double(response?.statusCode ?? 0)))
        case "response.getHeaders":
            return .success(jsObject(response?.headers ?? [:]))
        case "response.getHeader":
            let name = stringArgument(args, 0) ?? ""
            return .success(jsString(response?.headerValue(for: name)))
        case "response.getBody":
            return .success(jsString(response?.bodyText ?? ""))
        case "response.isBodyTruncated":
            return .success(jsBool(response?.bodyTruncated ?? false))
        case "response.getBodyByteCount":
            return .success(jsNumber(Double(response?.bodyByteCount ?? 0)))
        case "response.getDurationMs":
            return .success(jsNumber(response?.durationMs ?? 0))
        case "response.getStatusText":
            return .success(jsString(Self.statusText(forStatusCode: response?.statusCode ?? 0)))
        case "response.getHeaderByteCount":
            guard let response else { return .success(jsNumber(0)) }
            var bytes = 0
            for (name, value) in response.headers {
                bytes += (name + ": " + value + "\r\n").utf8.count
            }
            return .success(jsNumber(Double(bytes)))

        default:
            return .failure("脚本调用了不支持的桥接操作「\(op)」")
        }
    }

    private func lookup(_ rawKey: String?, in store: [String: String]) -> String? {
        guard let rawKey else { return nil }
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        return store[key]
    }

    private func setVariable(
        args: JSValue,
        into store: inout [String: String],
        mutations: inout [ScriptVariableMutation],
        kindLabel: String
    ) -> BridgeOutcome {
        let key = (stringArgument(args, 0) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .failure("\(kindLabel)名不能为空") }
        let value = stringArgument(args, 1) ?? ""
        store[key] = value
        mutations.append(.set(key: key, value: value))
        return .success(jsString(value))
    }

    private func unsetVariable(
        args: JSValue,
        from store: inout [String: String],
        mutations: inout [ScriptVariableMutation]
    ) -> BridgeOutcome {
        let key = (stringArgument(args, 0) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .success(jsBool(false)) }
        let existed = store.removeValue(forKey: key) != nil
        if existed {
            mutations.append(.unset(key: key))
        }
        return .success(jsBool(existed))
    }

    // MARK: - 小工具

    /// 脚本 `request.setHeader` / `request.setHeaders` 与主路径共用的请求头校验（`HTTPHeaderValidation`）：
    /// 空名、非法 token 字符、CR / LF / 控制字符都拒绝并给出中文原因。
    private static func headerIssue(name: String, value: String) -> String? {
        HTTPHeaderValidation.issue(name: name, value: value)
    }

    /// 按 Unicode 标量判断是否含换行（注意：Swift 里 `"\r\n"` 是单个 Character，不能用 `contains("\r")` / `contains("\n")`）。
    static func containsLineBreak(_ text: String) -> Bool {
        HTTPHeaderValidation.containsLineBreak(text)
    }

    static func integerValue(fromJSONText text: String) -> Int? {
        guard let value = JSONPathValue.parse(text) else { return nil }
        switch value {
        case .number(let number):
            guard number.isFinite, number == number.rounded(), abs(number) < 1e15 else { return nil }
            return Int(number)
        case .string(let string):
            return Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    static func stringValue(fromJSONText text: String) -> String {
        guard let value = JSONPathValue.parse(text) else { return text }
        if case .string(let string) = value { return string }
        return value.displayString
    }

    static func shortened(_ text: String, limit: Int = 24) -> String {
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    /// 超过 `limit` 字符就截断并补省略号（`assert.record` 用来封顶名字 / 消息长度）。
    static func clamped(_ text: String, limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    /// 常见 HTTP 状态码的英文 reason phrase（`pm.response.status` 用；未知状态码返回空串）。
    static func statusText(forStatusCode code: Int) -> String {
        switch code {
        case 100: return "Continue"
        case 101: return "Switching Protocols"
        case 102: return "Processing"
        case 103: return "Early Hints"
        case 200: return "OK"
        case 201: return "Created"
        case 202: return "Accepted"
        case 203: return "Non-Authoritative Information"
        case 204: return "No Content"
        case 205: return "Reset Content"
        case 206: return "Partial Content"
        case 207: return "Multi-Status"
        case 300: return "Multiple Choices"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 303: return "See Other"
        case 304: return "Not Modified"
        case 305: return "Use Proxy"
        case 307: return "Temporary Redirect"
        case 308: return "Permanent Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 402: return "Payment Required"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 406: return "Not Acceptable"
        case 407: return "Proxy Authentication Required"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 410: return "Gone"
        case 411: return "Length Required"
        case 412: return "Precondition Failed"
        case 413: return "Payload Too Large"
        case 414: return "URI Too Long"
        case 415: return "Unsupported Media Type"
        case 416: return "Range Not Satisfiable"
        case 417: return "Expectation Failed"
        case 418: return "I'm a teapot"
        case 421: return "Misdirected Request"
        case 422: return "Unprocessable Entity"
        case 423: return "Locked"
        case 424: return "Failed Dependency"
        case 425: return "Too Early"
        case 426: return "Upgrade Required"
        case 428: return "Precondition Required"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 451: return "Unavailable For Legal Reasons"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        case 505: return "HTTP Version Not Supported"
        case 506: return "Variant Also Negotiates"
        case 507: return "Insufficient Storage"
        case 508: return "Loop Detected"
        case 510: return "Not Extended"
        case 511: return "Network Authentication Required"
        default: return ""
        }
    }

    // MARK: - 预置脚本（注入白名单 API；不暴露文件系统 / 进程 / 网络）

    static let preludeSource = #"""
(function (nativeCall, withRequest, withResponse, withPmRequest) {
  "use strict";

  var USER_SOURCE = "trequest-script.js";

  function findUserLocation() {
    var line = 0;
    var column = 0;
    try {
      var stack = new Error().stack;
      if (typeof stack === "string") {
        var frames = stack.split("\n");
        for (var i = 0; i < frames.length; i++) {
          if (frames[i].indexOf(USER_SOURCE) >= 0) {
            var match = /trequest-script\.js:(\d+):(\d+)/.exec(frames[i]);
            if (match) {
              line = parseInt(match[1], 10);
              column = parseInt(match[2], 10);
              break;
            }
          }
        }
      }
    } catch (ignored) {}
    return { line: line, column: column };
  }

  function hostError(message) {
    var error = new Error(String(message));
    error.hostError = true;
    var location = findUserLocation();
    error.userLine = location.line;
    error.userColumn = location.column;
    return error;
  }

  function call(op, args) {
    var result;
    try {
      result = nativeCall(op, args || []);
    } catch (nativeFailure) {
      throw hostError("脚本桥接调用失败：" + (nativeFailure && nativeFailure.message ? nativeFailure.message : String(nativeFailure)));
    }
    if (!result || !result.ok) {
      throw hostError(result && result.error ? result.error : "脚本桥接调用失败");
    }
    return result.value;
  }

  function formatArgument(value) {
    if (typeof value === "string") return value;
    if (value === undefined) return "undefined";
    if (value === null) return "null";
    if (typeof value === "object") {
      try {
        var text = JSON.stringify(value);
        if (typeof text === "string") return text;
      } catch (ignored) {}
      return Object.prototype.toString.call(value);
    }
    return String(value);
  }

  function logWith(list) {
    var parts = [];
    for (var i = 0; i < list.length; i++) {
      parts.push(formatArgument(list[i]));
    }
    call("console.log", [parts.join(" ")]);
  }

  var consoleObject = {
    log: function () { logWith(arguments); },
    info: function () { logWith(arguments); },
    warn: function () { logWith(arguments); },
    error: function () { logWith(arguments); },
    debug: function () { logWith(arguments); }
  };

  function pairsFromObject(value, what) {
    if (value === null || typeof value !== "object") {
      throw hostError(what + " 必须是键值对对象，例如 { \"X-Token\": \"abc\" }");
    }
    var pairs = [];
    var keys = Object.keys(value);
    for (var i = 0; i < keys.length; i++) {
      pairs.push([String(keys[i]), String(value[keys[i]])]);
    }
    return pairs;
  }

  function makeStore(prefix) {
    return {
      get: function (key) { return call(prefix + ".get", [String(key)]); },
      set: function (key, value) { return call(prefix + ".set", [String(key), String(value)]); },
      unset: function (key) { return call(prefix + ".unset", [String(key)]); },
      has: function (key) { return call(prefix + ".has", [String(key)]); },
      all: function () { return call(prefix + ".all", []); },
      keys: function () { return call(prefix + ".keys", []); }
    };
  }

  function encodeExpected(value) {
    var text;
    try {
      text = JSON.stringify(value);
    } catch (ignored) {}
    if (typeof text !== "string") {
      text = JSON.stringify(String(value));
    }
    return text;
  }

  var assertObject = {
    status: function (expected) {
      if (expected === undefined) return call("assert.status", [false, ""]);
      return call("assert.status", [true, encodeExpected(expected)]);
    },
    isOk: function () { return call("assert.isOk", []); },
    jsonPath: function (path, expected) {
      if (expected === undefined) return call("assert.jsonPath", [String(path), false, ""]);
      return call("assert.jsonPath", [String(path), true, encodeExpected(expected)]);
    },
    responseTime: function (maxMs) { return call("assert.responseTime", [Number(maxMs)]); },
    header: function (name, expected) {
      if (expected === undefined) return call("assert.header", [String(name), false, ""]);
      return call("assert.header", [String(name), true, encodeExpected(expected)]);
    },
    bodyContains: function (text) { return call("assert.bodyContains", [String(text)]); },
    fail: function (message) {
      call("assert.fail", [message === undefined ? "" : String(message)]);
      return false;
    }
  };

  function credential(id) {
    return call("credential.resolve", [String(id)]);
  }

  globalThis.console = consoleObject;
  globalThis.assert = assertObject;
  globalThis.env = makeStore("env");
  globalThis.context = makeStore("context");
  globalThis.credential = credential;

  // Postman pm.* 兼容垫片（见 PmShim.swift）：只在脚本层实现，全部走现有 native 桥接操作。
  var installPmShim = \#(PmShim.source);
  installPmShim(call, hostError, logWith, withRequest, withResponse, withPmRequest);

  // 内置模块与安全 require 白名单（见 ScriptStdlib.swift）：只暴露 JS 层现造的对象，运算走 native 桥接。
  var installStdlib = \#(ScriptStdlib.source);
  installStdlib(call, hostError);

  if (withRequest) {
    globalThis.request = {
      get method() { return call("request.getMethod", []); },
      set method(value) { call("request.setMethod", [String(value)]); },
      get url() { return call("request.getUrl", []); },
      set url(value) { call("request.setUrl", [String(value)]); },
      get body() { return call("request.getBody", []); },
      set body(value) { call("request.setBody", [String(value)]); },
      get bodyEditable() { return call("request.isBodyEditable", []); },
      get headers() { return call("request.getHeaders", []); },
      set headers(value) { call("request.setHeaders", [pairsFromObject(value, "request.headers")]); },
      getHeader: function (name) { return call("request.getHeader", [String(name)]); },
      setHeader: function (name, value) { call("request.setHeader", [String(name), String(value)]); },
      removeHeader: function (name) { return call("request.removeHeader", [String(name)]); },
      hasHeader: function (name) { return call("request.hasHeader", [String(name)]); },
      get query() { return call("request.getQueryItems", []); },
      set query(value) { call("request.setQueryItems", [pairsFromObject(value, "request.query")]); },
      getQuery: function (name) { return call("request.getQueryParameter", [String(name)]); },
      setQuery: function (name, value) { call("request.setQueryParameter", [String(name), String(value)]); },
      removeQuery: function (name) { return call("request.removeQueryParameter", [String(name)]); },
      hasQuery: function (name) { return call("request.hasQueryParameter", [String(name)]); }
    };
  }

  if (withResponse) {
    globalThis.response = {
      get status() { return call("response.getStatus", []); },
      get headers() { return call("response.getHeaders", []); },
      getHeader: function (name) { return call("response.getHeader", [String(name)]); },
      get body() { return call("response.getBody", []); },
      get bodyTruncated() { return call("response.isBodyTruncated", []); },
      get bodyByteCount() { return call("response.getBodyByteCount", []); },
      get durationMs() { return call("response.getDurationMs", []); }
    };
  }
})
"""#
}
