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
    /// 请求级变量（多级变量作用域的最高层，覆盖 context / 集合 / 分组 / 环境变量）。
    /// nil 或空数组编码都不写这个键（旧项目 JSON 字节不变）；条目可以是 secret 变量（`KeyValueItem.isSecret`）。
    public var variables: [KeyValueItem]?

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
        variables: [KeyValueItem]? = nil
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
        // nil 与空数组等价（都表示「没有请求级变量」）：编码都不写键，解码也是空 → nil。
        self.variables = (variables?.isEmpty ?? true) ? nil : variables
    }

    enum CodingKeys: String, CodingKey {
        case id, name, method, url, queryItems, headers, body, auth
        case preRequestScript, postResponseScript, assertions
        case requestMode
        case variables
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
        // 请求级变量：缺字段 / 类型不对回退 nil；空数组也归 nil（与编码一致）。
        let decodedVariables = (try? container.decodeIfPresent([KeyValueItem].self, forKey: .variables)) ?? nil
        self.variables = (decodedVariables?.isEmpty ?? true) ? nil : decodedVariables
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
        // 只有非空请求级变量才写盘：旧项目 JSON 字节保持原样。
        if let variables, !variables.isEmpty {
            try container.encode(variables, forKey: .variables)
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
