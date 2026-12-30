import Foundation

/// 脚本运行限额（超时 / 响应体读取上限 / 日志上限 / 源码长度上限）。
///
/// 内存口径（见 `docs/MEMORY.md` §3.1）：脚本只按需读响应体前缀（默认 64 KB），不把大响应整块交给脚本；
/// 日志条数、单条长度与总长度都封顶，避免死循环里 `console.log` 把内存吃光。
///
/// 安全（审计 M4）：超时靠私有符号 `JSContextGroupSetExecutionTimeLimit`
///（`ScriptEngine.supportsExecutionTimeout` 暴露是否可用）。**默认 fail-closed**：
/// `requireTimeoutEnforcement == true` 且拿不到超时保护时，脚本**拒绝执行**（返回 ScriptError 说明原因），
/// 而不是静默无超时地跑（那样 `while(true){}` 会把发送线程永久卡住）。
/// 只有明确知道自己在做什么（例如单测里注入假超时实现）才把 `requireTimeoutEnforcement` 关掉。
public struct ScriptLimits: Codable, Equatable, Sendable {
    public static let defaultTimeoutMs = 2000
    public static let defaultResponseBodyByteLimit = 64 * 1024
    public static let defaultMaxLogEntries = 200
    public static let defaultMaxLogCharacters = 4000
    /// 单次脚本源码长度上限（字符数，默认 200_000 ≈ 200 KB）；`<= 0` 表示不限制。
    public static let defaultMaxScriptCharacters = 200_000
    /// 一次执行里全部日志字符总和上限（默认 20_000）；`<= 0` 表示不限制。
    public static let defaultMaxLogTotalCharacters = 20_000

    /// 单次脚本执行超时（毫秒；`<= 0` 表示不设超时，仅调试用）。
    public var timeoutMs: Int
    /// 后置脚本最多从响应体读多少字节（按需读前缀，不读全文）。
    public var responseBodyByteLimit: Int
    /// 最多保留多少条 `console.log` 日志（超出后追加一条省略提示）。
    public var maxLogEntries: Int
    /// 单条日志最多保留多少字符（超出截断）。
    public var maxLogCharacters: Int
    /// 全部日志字符总和上限（默认 20_000；超出后追加一条省略提示并停止记录）。
    public var maxLogTotalCharacters: Int
    /// 脚本源码长度上限（字符数，默认 200_000；超长脚本直接拒绝执行）。
    public var maxScriptCharacters: Int
    /// 是否需要强制超时保护（默认 true：超时保护不可用时**拒绝执行脚本**，fail-closed）。
    public var requireTimeoutEnforcement: Bool

    public init(
        timeoutMs: Int = ScriptLimits.defaultTimeoutMs,
        responseBodyByteLimit: Int = ScriptLimits.defaultResponseBodyByteLimit,
        maxLogEntries: Int = ScriptLimits.defaultMaxLogEntries,
        maxLogCharacters: Int = ScriptLimits.defaultMaxLogCharacters,
        maxLogTotalCharacters: Int = ScriptLimits.defaultMaxLogTotalCharacters,
        maxScriptCharacters: Int = ScriptLimits.defaultMaxScriptCharacters,
        requireTimeoutEnforcement: Bool = true
    ) {
        self.timeoutMs = timeoutMs
        self.responseBodyByteLimit = responseBodyByteLimit
        self.maxLogEntries = maxLogEntries
        self.maxLogCharacters = maxLogCharacters
        self.maxLogTotalCharacters = maxLogTotalCharacters
        self.maxScriptCharacters = maxScriptCharacters
        self.requireTimeoutEnforcement = requireTimeoutEnforcement
    }

    public static let `default` = ScriptLimits()

    /// 容忍解码：旧 JSON 缺新字段时用默认值（超时保护默认开启）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.timeoutMs = (try? container.decodeIfPresent(Int.self, forKey: .timeoutMs)) ?? Self.defaultTimeoutMs
        self.responseBodyByteLimit = (try? container.decodeIfPresent(Int.self, forKey: .responseBodyByteLimit)) ?? Self.defaultResponseBodyByteLimit
        self.maxLogEntries = (try? container.decodeIfPresent(Int.self, forKey: .maxLogEntries)) ?? Self.defaultMaxLogEntries
        self.maxLogCharacters = (try? container.decodeIfPresent(Int.self, forKey: .maxLogCharacters)) ?? Self.defaultMaxLogCharacters
        self.maxLogTotalCharacters = (try? container.decodeIfPresent(Int.self, forKey: .maxLogTotalCharacters)) ?? Self.defaultMaxLogTotalCharacters
        self.maxScriptCharacters = (try? container.decodeIfPresent(Int.self, forKey: .maxScriptCharacters)) ?? Self.defaultMaxScriptCharacters
        self.requireTimeoutEnforcement = (try? container.decodeIfPresent(Bool.self, forKey: .requireTimeoutEnforcement)) ?? true
    }
}

/// 一行请求头 / query 参数（脚本快照里用；保留顺序）。
public struct ScriptHeader: Equatable, Hashable, Sendable, Codable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// 前置脚本读写、后置脚本回传的请求快照。
///
/// 只有启用且 key 非空的 header / query 会进快照（与 `KeyValueItem.isUsable` 一致）；
/// 禁用的行在 `applying(to:)` 时原样保留。
public struct ScriptRequest: Equatable, Sendable {
    public var method: String
    public var url: String
    public var headers: [ScriptHeader]
    public var queryItems: [ScriptHeader]
    /// 请求体文本：`raw` 是文本原文；`none` 是空串；form / multipart / binary 也没有文本（且 `bodyEditable == false`）。
    public var body: String
    /// 请求体能否在脚本里当字符串改（`raw` / `none` 可以；form / multipart / binary 不可以）。
    public var bodyEditable: Bool

    public init(
        method: String = "GET",
        url: String = "",
        headers: [ScriptHeader] = [],
        queryItems: [ScriptHeader] = [],
        body: String = "",
        bodyEditable: Bool = true
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.queryItems = queryItems
        self.body = body
        self.bodyEditable = bodyEditable
    }
}

extension ScriptRequest {
    /// 从项目里的请求生成脚本快照。
    public init(_ request: APIRequest) {
        self.init(
            method: request.method.rawValue,
            url: request.url,
            headers: request.headers.filter { $0.isUsable }.map {
                ScriptHeader(name: $0.key.trimmingCharacters(in: .whitespaces), value: $0.value)
            },
            queryItems: request.queryItems.filter { $0.isUsable }.map {
                ScriptHeader(name: $0.key.trimmingCharacters(in: .whitespaces), value: $0.value)
            },
            body: Self.bodyText(of: request.body),
            bodyEditable: Self.isBodyEditable(request.body)
        )
    }

    /// 把前置脚本改过的快照写回请求。
    ///
    /// 规则：
    /// - `method` 是受支持的方法（GET / POST / PUT / PATCH / DELETE / HEAD / OPTIONS）才写回；
    /// - `url` 原样写回；
    /// - header / query：禁用的、key 为空的行原样保留在原位；启用行按「同名（不区分大小写）复用原行 id 更新名字和值」，
    ///   快照里没有的启用行视为脚本删除；快照里多出来的行追加为新行；
    /// - `body`：只有 `bodyEditable == true` 且内容确实变了才写回（`raw` 保留原 Content-Type；原为 `none` 时非空 body 写 `text/plain`）。
    public func applying(to request: APIRequest) -> APIRequest {
        var updated = request
        if let normalizedMethod = HTTPMethod(rawValue: method.uppercased()) {
            updated.method = normalizedMethod
        }
        updated.url = url
        updated.headers = Self.merging(headers, into: request.headers)
        updated.queryItems = Self.merging(queryItems, into: request.queryItems)

        if bodyEditable {
            let originalText = Self.bodyText(of: request.body)
            if body != originalText {
                switch request.body {
                case .raw(_, let contentType):
                    updated.body = .raw(text: body, contentType: contentType)
                case .none:
                    updated.body = body.isEmpty ? .none : .raw(text: body, contentType: "text/plain")
                case .formUrlEncoded, .multipart, .binary, .binaryFile:
                    break
                }
            }
        }
        return updated
    }

    static func bodyText(of body: RequestBody) -> String {
        switch body {
        case .raw(let text, _):
            return text
        case .none:
            return ""
        case .formUrlEncoded, .multipart, .binary, .binaryFile:
            return ""
        }
    }

    static func isBodyEditable(_ body: RequestBody) -> Bool {
        switch body {
        case .raw, .none:
            return true
        case .formUrlEncoded, .multipart, .binary, .binaryFile:
            return false
        }
    }

    static func merging(_ entries: [ScriptHeader], into originals: [KeyValueItem]) -> [KeyValueItem] {
        var consumed = [Bool](repeating: false, count: entries.count)
        var result: [KeyValueItem] = []
        for item in originals {
            guard item.isUsable else {
                result.append(item)
                continue
            }
            let key = item.key.trimmingCharacters(in: .whitespaces)
            guard let index = entries.indices.first(where: {
                !consumed[$0] && entries[$0].name.caseInsensitiveCompare(key) == .orderedSame
            }) else {
                continue
            }
            consumed[index] = true
            var updated = item
            updated.key = entries[index].name
            updated.value = entries[index].value
            result.append(updated)
        }
        for (index, entry) in entries.enumerated() where !consumed[index] {
            result.append(KeyValueItem(key: entry.name, value: entry.value, enabled: true))
        }
        return result
    }
}

/// 脚本对环境变量 / 上下文变量的变更（有序，可顺序回放）。
public enum ScriptVariableMutation: Equatable, Sendable, Codable {
    case set(key: String, value: String)
    case unset(key: String)

    public var key: String {
        switch self {
        case .set(let key, _), .unset(let key):
            return key
        }
    }

    /// 把这一条变更应用到变量表上。
    public func apply(to variables: inout [String: String]) {
        switch self {
        case .set(let key, let value):
            variables[key] = value
        case .unset(let key):
            variables.removeValue(forKey: key)
        }
    }

    /// 返回应用变更后的新变量表（不改原字典）。
    public func applying(to variables: [String: String]) -> [String: String] {
        var copy = variables
        apply(to: &copy)
        return copy
    }

    /// 按顺序回放一组变更。
    public static func apply(_ mutations: [ScriptVariableMutation], to variables: inout [String: String]) {
        for mutation in mutations {
            mutation.apply(to: &variables)
        }
    }
}

/// 脚本错误种类。
public enum ScriptErrorKind: String, Codable, Equatable, Sendable {
    /// 语法错误（`SyntaxError`）。
    case syntax
    /// 运行期错误（JS 抛异常 / 桥接调用参数不合法等）。
    case runtime
    /// 执行超时（死循环等，被 JavaScriptCore 强制终止）。
    case timeout
}

/// 脚本错误信息（中文说明 + 原始错误 + 行号）。
public struct ScriptErrorInfo: Equatable, Sendable, Codable {
    public let kind: ScriptErrorKind
    /// 中文错误说明（拿得到行号时会带「第 n 行」）。
    public let message: String
    /// JavaScriptCore 原始错误文本（排错用）。
    public let detail: String?
    /// 出错行号（1-based；拿不到时为 nil）。
    public let line: Int?
    public let column: Int?

    public init(kind: ScriptErrorKind, message: String, detail: String? = nil, line: Int? = nil, column: Int? = nil) {
        self.kind = kind
        self.message = message
        self.detail = detail
        self.line = line
        self.column = column
    }
}

/// 响应快照：状态码 / 头 / 耗时 / 按需读到的响应体文本前缀。
///
/// 响应体只读前 `bodyByteLimit` 字节（`ResponseBody.readPrefix`），不整块读进内存；
/// `bodyTruncated` 标记后面还有内容没读；`bodyIsText == false` 表示响应体不是可解码的 UTF-8 文本（或含二进制控制字节）。
public struct ScriptResponseSnapshot: Equatable, Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let durationMs: Double
    public let bodyText: String
    /// 响应体完整字节数。
    public let bodyByteCount: Int
    /// 是否只读了响应体前面一段。
    public let bodyTruncated: Bool
    /// 读到的字节能否当文本用。
    public let bodyIsText: Bool

    public init(
        statusCode: Int,
        headers: [String: String] = [:],
        durationMs: Double = 0,
        bodyText: String = "",
        bodyByteCount: Int? = nil,
        bodyTruncated: Bool = false,
        bodyIsText: Bool = true
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.durationMs = durationMs
        self.bodyText = bodyText
        self.bodyByteCount = bodyByteCount ?? bodyText.utf8.count
        self.bodyTruncated = bodyTruncated
        self.bodyIsText = bodyIsText
    }

    /// 从 `HTTPResponse` 构造：只读响应体前 `bodyByteLimit` 字节（默认 64 KB）。
    public init(response: HTTPResponse, bodyByteLimit: Int = ScriptLimits.defaultResponseBodyByteLimit) {
        let read = Self.readBodyText(from: response.body, byteLimit: bodyByteLimit)
        self.init(
            statusCode: response.statusCode,
            headers: response.headers,
            durationMs: response.durationMs,
            bodyText: read.text,
            bodyByteCount: read.byteCount,
            bodyTruncated: read.truncated,
            bodyIsText: read.isText
        )
    }

    /// 按字节上限从 `ResponseBody` 读文本前缀（`ResponseBody` 的 `totalBytesRead` 可用来验证只读了前缀）。
    public static func readBodyText(
        from body: ResponseBody,
        byteLimit: Int
    ) -> (text: String, byteCount: Int, truncated: Bool, isText: Bool) {
        let total = body.byteCount
        let limit = max(byteLimit, 0)
        guard total > 0 else {
            return ("", 0, false, true)
        }
        guard limit > 0 else {
            return ("", total, true, false)
        }
        let data = (try? body.readPrefix(maxBytes: limit)) ?? Data()
        let truncated = data.count < total
        if ResponseBodyDisplay.containsBinaryControlBytes(data) {
            return ("", total, truncated, false)
        }
        if let text = ResponseBodyDisplay.decodeUTF8Prefix(data) {
            return (text, total, truncated, true)
        }
        return ("", total, truncated, false)
    }

    /// 取响应头（名字不区分大小写；同名多个时取任意一个命中的值）。
    public func headerValue(for name: String) -> String? {
        if let exact = headers[name] { return exact }
        let lowered = name.lowercased()
        for (key, value) in headers where key.lowercased() == lowered {
            return value
        }
        return nil
    }
}

/// 前置脚本入参。
public struct PreRequestScriptInput: Sendable {
    public var script: String
    public var request: ScriptRequest
    public var environment: [String: String]
    public var context: [String: String]
    /// 集合级变量（只读）：`pm.collectionVariables.get / has` 用（`RequestExecution.prepare` 从 `inheritance` 取）。
    public var collectionVariables: [String: String]
    /// `credential(id)` 桥接回调（可选；M3 第一版不接真实 vault，由调用方注入）。
    public var credentialProvider: (@Sendable (String) -> String?)?
    public var limits: ScriptLimits
    /// 执行超时保护实现（默认 `ScriptTimeoutEnforcer.system`；单测可注入假实现验证 fail-closed）。
    public var timeoutEnforcer: ScriptTimeoutEnforcer

    public init(
        script: String,
        request: ScriptRequest,
        environment: [String: String] = [:],
        context: [String: String] = [:],
        collectionVariables: [String: String] = [:],
        credentialProvider: (@Sendable (String) -> String?)? = nil,
        limits: ScriptLimits = .default,
        timeoutEnforcer: ScriptTimeoutEnforcer = .system
    ) {
        self.script = script
        self.request = request
        self.environment = environment
        self.context = context
        self.collectionVariables = collectionVariables
        self.credentialProvider = credentialProvider
        self.limits = limits
        self.timeoutEnforcer = timeoutEnforcer
    }
}

/// 前置脚本执行结果。脚本即使抛错，出错前改过的请求 / 变量 / 日志 / 断言也会保留（`error` 非 nil 表示脚本未能跑完）。
public struct PreRequestScriptResult: Equatable, Sendable {
    /// 脚本改过的请求快照（脚本没改就是入参快照）。
    public let request: ScriptRequest
    public let requestModified: Bool
    public let environment: [String: String]
    public let environmentMutations: [ScriptVariableMutation]
    public let context: [String: String]
    public let contextMutations: [ScriptVariableMutation]
    public let logs: [String]
    public let assertions: [AssertionOutcome]
    public let error: ScriptErrorInfo?
    public let durationMs: Double

    public var timedOut: Bool { error?.kind == .timeout }
    public var failedAssertions: [AssertionOutcome] { assertions.filter { !$0.passed } }
    public var hasFailedAssertions: Bool { assertions.contains { !$0.passed } }

    public init(
        request: ScriptRequest,
        requestModified: Bool,
        environment: [String: String],
        environmentMutations: [ScriptVariableMutation],
        context: [String: String],
        contextMutations: [ScriptVariableMutation],
        logs: [String],
        assertions: [AssertionOutcome],
        error: ScriptErrorInfo?,
        durationMs: Double
    ) {
        self.request = request
        self.requestModified = requestModified
        self.environment = environment
        self.environmentMutations = environmentMutations
        self.context = context
        self.contextMutations = contextMutations
        self.logs = logs
        self.assertions = assertions
        self.error = error
        self.durationMs = durationMs
    }
}

/// 后置脚本入参。
public struct PostResponseScriptInput: Sendable {
    public var script: String
    public var response: ScriptResponseSnapshot
    public var environment: [String: String]
    public var context: [String: String]
    /// 集合级变量（只读）：`pm.collectionVariables.get / has` 用。
    public var collectionVariables: [String: String]
    public var credentialProvider: (@Sendable (String) -> String?)?
    public var limits: ScriptLimits
    /// 执行超时保护实现（默认 `ScriptTimeoutEnforcer.system`；单测可注入假实现验证 fail-closed）。
    public var timeoutEnforcer: ScriptTimeoutEnforcer
    /// 请求快照（可选）：只给 `pm.request.*` 兼容垫片用（后置脚本里 `pm.request.url / method / headers` 可读）；
    /// nil 时后置脚本没有 `pm.request`。全局 `request` 对象仍只在预置脚本的前置阶段暴露。
    public var request: ScriptRequest?

    public init(
        script: String,
        response: ScriptResponseSnapshot,
        environment: [String: String] = [:],
        context: [String: String] = [:],
        collectionVariables: [String: String] = [:],
        credentialProvider: (@Sendable (String) -> String?)? = nil,
        limits: ScriptLimits = .default,
        timeoutEnforcer: ScriptTimeoutEnforcer = .system,
        request: ScriptRequest? = nil
    ) {
        self.script = script
        self.response = response
        self.environment = environment
        self.context = context
        self.collectionVariables = collectionVariables
        self.credentialProvider = credentialProvider
        self.limits = limits
        self.timeoutEnforcer = timeoutEnforcer
        self.request = request
    }
}

/// 后置脚本执行结果。脚本抛错时出错前收集的日志 / 断言 / 上下文变更同样保留。
public struct PostResponseScriptResult: Equatable, Sendable {
    public let environment: [String: String]
    public let environmentMutations: [ScriptVariableMutation]
    public let context: [String: String]
    public let contextMutations: [ScriptVariableMutation]
    public let logs: [String]
    public let assertions: [AssertionOutcome]
    public let error: ScriptErrorInfo?
    public let durationMs: Double

    public var timedOut: Bool { error?.kind == .timeout }
    public var failedAssertions: [AssertionOutcome] { assertions.filter { !$0.passed } }
    public var hasFailedAssertions: Bool { assertions.contains { !$0.passed } }

    public init(
        environment: [String: String],
        environmentMutations: [ScriptVariableMutation],
        context: [String: String],
        contextMutations: [ScriptVariableMutation],
        logs: [String],
        assertions: [AssertionOutcome],
        error: ScriptErrorInfo?,
        durationMs: Double
    ) {
        self.environment = environment
        self.environmentMutations = environmentMutations
        self.context = context
        self.contextMutations = contextMutations
        self.logs = logs
        self.assertions = assertions
        self.error = error
        self.durationMs = durationMs
    }
}
