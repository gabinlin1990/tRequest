import Foundation

/// 一条请求定义。可单独存在于集合树的叶子节点。
///
/// 脚本与断言（M3）跟请求一起存在 `collections/<id>.json` 里（可 Git 同步的请求模板内容）：
/// - `preRequestScript` / `postResponseScript`：JavaScript 源码（空串 = 没写脚本）；
/// - `assertions`：声明式断言规则（`AssertionRule`，顺序即执行顺序）。
/// 旧项目没有这三个字段：解码时给默认值（空串 / 空数组）；为空时编码也不写这三个键，保持 JSON 简洁。
public struct APIRequest: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var method: HTTPMethod
    public var url: String
    public var queryItems: [KeyValueItem]
    public var headers: [KeyValueItem]
    public var body: RequestBody
    public var auth: APIAuthRef
    /// 前置脚本（发送前运行，可改 method / url / headers / query / body、env、context；出错中止发送）。
    public var preRequestScript: String
    /// 后置脚本（收到响应后运行，可读响应、写 context、assert.*）。
    public var postResponseScript: String
    /// 声明式断言规则（响应到达后按顺序执行）。
    public var assertions: [AssertionRule]
    /// 请求模式：普通 HTTP（默认）或 SSE（Server-Sent Events 事件流）。
    /// 缺字段 / 未知值解码回退 `.http`；为 `.http` 时编码不写这个键（旧 JSON 字节不变）。
    public var requestMode: RequestMode
    /// 请求级超时覆盖（秒）：>0 且有限时优先于全局超时；0 / 负数 / 非数忽略（用全局超时）。
    /// 为 nil 时不写盘（旧 JSON 字节不变）。
    public var timeoutOverride: Double?
    /// 请求级重定向策略覆盖（`follow` / `none`）；nil = 用默认（跟随）。未知值忽略（nil）；nil 时不写盘。
    public var redirectPolicyOverride: RedirectPolicyOverride?
    /// 请求级变量（多级变量作用域的最高层，覆盖 context / 集合 / 分组 / 环境变量）。
    /// nil 或空数组编码都不写这个键（旧项目 JSON 字节不变）；条目可以是 secret 变量（`KeyValueItem.isSecret`）。
    public var variables: [KeyValueItem]?
    /// GraphQL 请求内容（M2.5 第一版）：非 nil 时按 GraphQL over HTTP 发送（HTTP + JSON body，
    /// body 由 `GraphQLRequestPreparer` 从 `query` / `variables` / `operationName` 生成，忽略 `body` 字段；
    /// 未显式写 `Content-Type` 时补 `application/json`）。优先级高于 `requestMode` / `.sse` 与 `body`（App 界面应互斥）。
    /// nil 时不写 `graphQL` 键（旧项目 JSON 字节不变）；解码时类型不对（非对象）回退 nil。
    public var graphQL: GraphQLRequest?
    /// 保存的响应示例（类似 Postman saved examples）：一次真实响应的文本快照，用于 API 文档 / 回归对照 / 离线查看。
    /// 规则见 `ResponseExample` / `ResponseExampleBuilder`（正文 ≤ 16 KB、敏感头不存、二进制只存元信息）/
    /// `ResponseExampleManager`（单请求 ≤ 20 条、≤ 100 KB，超了淘汰最旧）。
    /// 空数组编码不写这个键（旧项目 JSON 字节不变）；解码缺字段 / 类型不对 → 空数组，坏条目逐条跳过。
    public var examples: [ResponseExample]

    public init(
        id: UUID = UUID(),
        name: String = "New Request",
        method: HTTPMethod = .get,
        url: String = "",
        queryItems: [KeyValueItem] = [],
        headers: [KeyValueItem] = [],
        body: RequestBody = .none,
        auth: APIAuthRef = .none,
        preRequestScript: String = "",
        postResponseScript: String = "",
        assertions: [AssertionRule] = [],
        requestMode: RequestMode = .http,
        timeoutOverride: Double? = nil,
        redirectPolicyOverride: RedirectPolicyOverride? = nil,
        variables: [KeyValueItem]? = nil,
        graphQL: GraphQLRequest? = nil,
        examples: [ResponseExample] = []
    ) {
        self.id = id
        self.name = name
        self.method = method
        self.url = url
        self.queryItems = queryItems
        self.headers = headers
        self.body = body
        self.auth = auth
        self.preRequestScript = preRequestScript
        self.postResponseScript = postResponseScript
        self.assertions = assertions
        self.requestMode = requestMode
        self.timeoutOverride = timeoutOverride
        self.redirectPolicyOverride = redirectPolicyOverride
        // nil 与空数组等价（都表示「没有请求级变量」）：编码都不写键，解码也是空 → nil。
        self.variables = (variables?.isEmpty ?? true) ? nil : variables
        self.graphQL = graphQL
        self.examples = examples
    }

    enum CodingKeys: String, CodingKey {
        case id, name, method, url, queryItems, headers, body, auth
        case preRequestScript, postResponseScript, assertions
        case requestMode
        case timeoutOverride, redirectPolicyOverride
        case variables
        case graphQL
        case examples
    }

    /// 容忍解码：缺字段给默认值，未知字段忽略。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? "New Request"
        self.method = (try? container.decodeIfPresent(HTTPMethod.self, forKey: .method)) ?? .get
        self.url = (try? container.decodeIfPresent(String.self, forKey: .url)) ?? ""
        self.queryItems = (try? container.decodeIfPresent([KeyValueItem].self, forKey: .queryItems)) ?? []
        self.headers = (try? container.decodeIfPresent([KeyValueItem].self, forKey: .headers)) ?? []
        self.body = (try? container.decodeIfPresent(RequestBody.self, forKey: .body)) ?? .none
        self.auth = (try? container.decodeIfPresent(APIAuthRef.self, forKey: .auth)) ?? .none
        self.preRequestScript = Self.decodeScript(container, key: .preRequestScript)
        self.postResponseScript = Self.decodeScript(container, key: .postResponseScript)
        // 逐条解码断言规则：坏条目跳过，好条目保留（整个文件不因一条坏断言解析失败）。
        if let rawRules = try? container.decodeIfPresent([AssertionRule].self, forKey: .assertions) {
            self.assertions = rawRules
        } else if let rawList = try? container.decodeIfPresent([LossyAssertionRule].self, forKey: .assertions) {
            self.assertions = rawList.compactMap(\.value)
        } else {
            self.assertions = []
        }
        // 请求模式：缺字段 / 类型不对 / 未知值一律回退 `.http`（旧项目文件行为不变）。
        let rawMode = (try? container.decodeIfPresent(String.self, forKey: .requestMode)) ?? nil
        self.requestMode = RequestMode(looseValue: rawMode)
        // 请求级覆盖：类型不对 / 0 / 负数 / 非有限值 / 未知值一律当没有（用全局默认），不崩。
        let rawTimeout = (try? container.decodeIfPresent(Double.self, forKey: .timeoutOverride)) ?? nil
        if let rawTimeout, rawTimeout.isFinite, rawTimeout > 0 {
            self.timeoutOverride = rawTimeout
        } else {
            self.timeoutOverride = nil
        }
        let rawRedirect = (try? container.decodeIfPresent(String.self, forKey: .redirectPolicyOverride)) ?? nil
        self.redirectPolicyOverride = rawRedirect.flatMap(RedirectPolicyOverride.init(rawValue:))
        // 请求级变量：缺字段 / 类型不对回退 nil；空数组也归 nil（与编码一致）。
        let decodedVariables = (try? container.decodeIfPresent([KeyValueItem].self, forKey: .variables)) ?? nil
        self.variables = (decodedVariables?.isEmpty ?? true) ? nil : decodedVariables
        // GraphQL：缺字段 / 类型不对（非对象）回退 nil；对象内字段逐项容错（见 GraphQLRequest）。
        self.graphQL = (try? container.decodeIfPresent(GraphQLRequest.self, forKey: .graphQL)) ?? nil
        // 响应示例：缺字段 / 类型不对回退空数组；坏条目（不是对象 / 既没 name 也没 savedAt）逐条跳过。
        if let rawExamples = try? container.decodeIfPresent([ResponseExample].self, forKey: .examples) {
            self.examples = rawExamples
        } else if let lossyExamples = try? container.decodeIfPresent([LossyResponseExample].self, forKey: .examples) {
            self.examples = lossyExamples.compactMap(\.value)
        } else {
            self.examples = []
        }
    }

    /// 是否按 GraphQL over HTTP 发送（`graphQL != nil`）。
    public var isGraphQL: Bool { graphQL != nil }

    /// 生效的超时秒数：`timeoutOverride` 有效（>0 且有限）时优先，否则用传入的全局超时。
    public func effectiveTimeout(default defaultTimeout: TimeInterval) -> TimeInterval {
        guard let timeoutOverride, timeoutOverride.isFinite, timeoutOverride > 0 else {
            return defaultTimeout
        }
        return timeoutOverride
    }

    /// 生效的请求级重定向策略（没设置时为 nil = 用客户端默认策略）。
    public var effectiveRedirectPolicy: HTTPRedirectPolicy? {
        redirectPolicyOverride?.policy
    }

    /// 字符串字段容忍解码：缺字段 / 类型不对（比如被手改成数字）回退空串，不崩。
    private static func decodeScript(_ container: KeyedDecodingContainer<CodingKeys>, key: CodingKeys) -> String {
        if let text = try? container.decodeIfPresent(String.self, forKey: key) { return text }
        return ""
    }

    /// 只有非空值才写盘：旧项目（没脚本 / 没断言）的请求 JSON 保持原样。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(method, forKey: .method)
        try container.encode(url, forKey: .url)
        try container.encode(queryItems, forKey: .queryItems)
        try container.encode(headers, forKey: .headers)
        try container.encode(body, forKey: .body)
        try container.encode(auth, forKey: .auth)
        if !preRequestScript.isEmpty {
            try container.encode(preRequestScript, forKey: .preRequestScript)
        }
        if !postResponseScript.isEmpty {
            try container.encode(postResponseScript, forKey: .postResponseScript)
        }
        if !assertions.isEmpty {
            try container.encode(assertions, forKey: .assertions)
        }
        // 只有非默认模式才写盘：旧项目（.http）的请求 JSON 字节保持原样。
        if requestMode != .http {
            try container.encode(requestMode.rawValue, forKey: .requestMode)
        }
        if let timeoutOverride, timeoutOverride.isFinite, timeoutOverride > 0 {
            try container.encode(timeoutOverride, forKey: .timeoutOverride)
        }
        if let redirectPolicyOverride {
            try container.encode(redirectPolicyOverride.rawValue, forKey: .redirectPolicyOverride)
        }
        // 只有非空请求级变量才写盘：旧项目 JSON 字节保持原样。
        if let variables, !variables.isEmpty {
            try container.encode(variables, forKey: .variables)
        }
        // 只有设置了 GraphQL 才写盘：旧项目（graphQL == nil）JSON 字节不变。
        if let graphQL {
            try container.encode(graphQL, forKey: .graphQL)
        }
        // 只有有示例才写盘：旧项目（没有示例）JSON 字节不变。
        if !examples.isEmpty {
            try container.encode(examples, forKey: .examples)
        }
    }
}

/// 请求级重定向策略覆盖（`APIRequest.redirectPolicyOverride`）。
/// 缺省 / 未知值 → nil（跟随默认）；只认 `follow` / `none`。
///
/// 注意：`APIRequest(redirectPolicyOverride: .none)` 里的 `.none` 会被 Swift 解析成 `Optional.none`（= nil）！
/// 要显式写 `RedirectPolicyOverride.none`。
public enum RedirectPolicyOverride: String, Codable, Sendable, Equatable {
    case follow
    case none

    public var policy: HTTPRedirectPolicy {
        switch self {
        case .follow: return .follow
        case .none: return .none
        }
    }
}

/// 逐条容错解码 `[AssertionRule]`：某一条坏规则（不是对象 / 字段全错）跳过，不影响其它规则。
private struct LossyAssertionRule: Decodable {
    let value: AssertionRule?

    init(from decoder: Decoder) throws {
        value = try? AssertionRule(from: decoder)
    }
}
