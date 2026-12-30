import Foundation

/// 最终请求里的一行请求头（变量已解析；同名头后者覆盖前者，不区分大小写）。
public struct HeaderField: Equatable, Sendable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// 一次占位符诊断的结果：哪些普通变量没定义、哪些凭证引用没解析。
public struct UnresolvedPlaceholders: Equatable, Sendable {
    /// 未定义的普通变量名（去空白、按出现顺序去重）。
    public var variables: [String]
    /// 未解析的凭证引用 ID（`{{cred:<id>}}` 的 `<id>`，按出现顺序去重）。
    public var credentials: [String]

    public init(variables: [String] = [], credentials: [String] = []) {
        self.variables = variables
        self.credentials = credentials
    }

    public var isEmpty: Bool { variables.isEmpty && credentials.isEmpty }

    /// 给界面用的一句话提示（例如「未定义变量：baseUrl、token；未解析凭证：sso」）；没有未解析项时为 nil。
    public var hint: String? {
        guard !isEmpty else { return nil }
        var parts: [String] = []
        if !variables.isEmpty {
            parts.append("未定义变量：\(variables.joined(separator: "、"))")
        }
        if !credentials.isEmpty {
            parts.append("未解析凭证：\(credentials.joined(separator: "、"))")
        }
        return parts.joined(separator: "；")
    }
}

/// 变量解析后的最终请求：URL（含 query）、请求头、请求体，以及没解析出来的占位符。
///
/// 由 `RequestPreparer.prepare` 产出；`HTTPClient.send(_:timeout:)` 可以直接发它。
/// 没解析出来的占位符**原样保留**在最终请求里（不会静默丢掉，也不拦发送），
/// 同时列在 `unresolved` 里，由界面提示用户。
public struct RequestPreparation: Equatable, Sendable {
    public var method: HTTPMethod
    /// 最终 URL：URL 字段已经过变量替换，启用的 query 参数已合并进来（保留 URL 里原有的参数）。
    public var url: URL
    /// 最终请求头（按解析顺序；同名头不区分大小写，后者覆盖前者；含编码器补的 Content-Type）。
    public var headers: [HeaderField]
    /// 最终的请求体字节；没有请求体时为 nil。
    public var body: Data?
    /// 没解析出来的占位符。
    public var unresolved: UnresolvedPlaceholders

    public init(
        method: HTTPMethod,
        url: URL,
        headers: [HeaderField] = [],
        body: Data? = nil,
        unresolved: UnresolvedPlaceholders = UnresolvedPlaceholders()
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.unresolved = unresolved
    }

    public var unresolvedVariables: [String] { unresolved.variables }
    public var unresolvedCredentials: [String] { unresolved.credentials }
    /// 一句话提示（见 `UnresolvedPlaceholders.hint`）。
    public var unresolvedHint: String? { unresolved.hint }
    public var hasUnresolvedPlaceholders: Bool { !unresolved.isEmpty }

    /// 取某个请求头的最终值（不区分大小写）。
    public func headerValue(for name: String) -> String? {
        headers.last { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// 组装可直接交给 `URLSession` 的 `URLRequest`。
    public func makeURLRequest(timeout: TimeInterval = 60) -> URLRequest {
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method.rawValue
        urlRequest.timeoutInterval = timeout
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        for header in headers {
            urlRequest.setValue(header.value, forHTTPHeaderField: header.name)
        }
        urlRequest.httpBody = body
        return urlRequest
    }
}

/// 把 `APIRequest` + 环境变量解析成最终请求的纯函数。
///
/// 变量作用域（优先级从高到低，就近覆盖）：
/// 1. `overrides`（请求级 / 脚本级覆盖，预留扩展点；目前请求模型里还没有独立变量表）；
/// 2. 环境变量（`APIEnvironment.variableContext`：只取启用且 key 非空的条目）。
///
/// 集合 / 项目 / 全局级变量以后要加时，只需在 `prepare` 里把对应的字典合并进 `context`
///（优先级低于 `overrides`、高于环境变量），`VariableResolver` 与调用方都不用变。
///
/// `{{cred:<id>}}` 属于凭证命名空间：不走普通变量，交给 `credentialProvider`
///（M2 凭证仓库接入前为 nil，会原样保留并列进 `unresolved.credentials`）。
public enum RequestPreparer {

    /// 用环境 + 覆盖变量准备请求。
    public static func prepare(
        _ request: APIRequest,
        environment: APIEnvironment?,
        overrides: [String: String] = [:],
        credentialProvider: VariableResolver.PlaceholderProvider? = nil
    ) throws -> RequestPreparation {
        try prepare(
            request,
            resolver: VariableResolver(context: mergedContext(environment: environment, overrides: overrides),
                                       extraProvider: credentialProvider)
        )
    }

    /// 用现成的变量字典准备请求（`HTTPClient.send(_:variables:...)` 走这条）。
    public static func prepare(
        _ request: APIRequest,
        variables: [String: String],
        credentialProvider: VariableResolver.PlaceholderProvider? = nil
    ) throws -> RequestPreparation {
        try prepare(
            request,
            resolver: VariableResolver(context: variables, extraProvider: credentialProvider)
        )
    }

    /// 用现成的 `VariableResolver` 准备请求；解析过程中没解析出来的占位符会被收集起来。
    public static func prepare(
        _ request: APIRequest,
        resolver base: VariableResolver
    ) throws -> RequestPreparation {
        let diagnostics = VariableDiagnostics()
        var resolver = base
        resolver.diagnostics = diagnostics

        let rawURLString = resolver.resolve(request.url).trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: rawURLString) else {
            throw HTTPClientError.invalidURL(rawURLString)
        }

        // 追加 query 参数（保留 URL 里已经写死的参数）。
        let extraQueryItems = request.queryItems.compactMap { item -> URLQueryItem? in
            guard item.isUsable else { return nil }
            let key = resolver.resolve(item.key)
            let value = resolver.resolve(item.value)
            return URLQueryItem(name: key, value: value)
        }
        if !extraQueryItems.isEmpty {
            components.queryItems = (components.queryItems ?? []) + extraQueryItems
        }

        guard let url = components.url else {
            throw HTTPClientError.invalidURL(rawURLString)
        }

        // 请求头（后写的覆盖先写的，不区分大小写）。
        var headers: [HeaderField] = []
        var hasExplicitContentType = false
        for item in request.headers where item.isUsable {
            let key = resolver.resolve(item.key).trimmingCharacters(in: .whitespaces)
            let value = resolver.resolve(item.value)
            if key.caseInsensitiveCompare("Content-Type") == .orderedSame {
                hasExplicitContentType = true
            }
            setHeader(HeaderField(name: key, value: value), in: &headers)
        }

        // 请求体（编码器内部也会走同一个 resolver，所以其中的未定义变量同样会被收集）。
        var bodyData: Data?
        if let encoded = try BodyEncoder.encode(request.body, resolver: resolver) {
            bodyData = encoded.data
            if !hasExplicitContentType, let contentType = encoded.contentType {
                setHeader(HeaderField(name: "Content-Type", value: contentType), in: &headers)
            }
        }

        return RequestPreparation(
            method: request.method,
            url: url,
            headers: headers,
            body: bodyData,
            unresolved: UnresolvedPlaceholders(
                variables: diagnostics.unresolvedVariables,
                credentials: diagnostics.unresolvedCredentials
            )
        )
    }

    /// 只做占位符诊断：不编码请求体字节、不读 multipart 文件、不发请求。
    ///
    /// 给界面实时提示「未定义变量」用（例如当前草稿 + 当前环境）。扫描的字段与
    /// `prepare` 一致：URL、启用的 query 的 key/value、启用的请求头 key/value、请求体里会被替换的文本。
    public static func diagnose(
        _ request: APIRequest,
        environment: APIEnvironment? = nil,
        overrides: [String: String] = [:],
        credentialProvider: VariableResolver.PlaceholderProvider? = nil
    ) -> UnresolvedPlaceholders {
        diagnose(
            request,
            resolver: VariableResolver(context: mergedContext(environment: environment, overrides: overrides),
                                       extraProvider: credentialProvider)
        )
    }

    /// 用现成的变量字典做占位符诊断。
    public static func diagnose(
        _ request: APIRequest,
        variables: [String: String],
        credentialProvider: VariableResolver.PlaceholderProvider? = nil
    ) -> UnresolvedPlaceholders {
        diagnose(request, resolver: VariableResolver(context: variables, extraProvider: credentialProvider))
    }

    /// 用现成的 `VariableResolver` 做占位符诊断。
    public static func diagnose(_ request: APIRequest, resolver: VariableResolver) -> UnresolvedPlaceholders {
        let diagnostics = VariableDiagnostics()
        var resolver = resolver
        resolver.diagnostics = diagnostics

        _ = resolver.resolve(request.url)
        for item in request.queryItems where item.isUsable {
            _ = resolver.resolve(item.key)
            _ = resolver.resolve(item.value)
        }
        for item in request.headers where item.isUsable {
            _ = resolver.resolve(item.key)
            _ = resolver.resolve(item.value)
        }
        scanBody(request.body, resolver: resolver)

        return UnresolvedPlaceholders(
            variables: diagnostics.unresolvedVariables,
            credentials: diagnostics.unresolvedCredentials
        )
    }

    // MARK: - 内部工具

    private static func mergedContext(environment: APIEnvironment?, overrides: [String: String]) -> [String: String] {
        var context = environment?.variableContext ?? [:]
        for (key, value) in overrides {
            context[key] = value
        }
        return context
    }

    private static func setHeader(_ field: HeaderField, in headers: inout [HeaderField]) {
        if let index = headers.lastIndex(where: { $0.name.caseInsensitiveCompare(field.name) == .orderedSame }) {
            headers[index] = field
        } else {
            headers.append(field)
        }
    }

    /// 与 `BodyEncoder.encode` 保持同一份「哪些文本会被替换」的字段清单（不读文件、不解码字节）。
    private static func scanBody(_ body: RequestBody, resolver: VariableResolver) {
        switch body {
        case .none, .binary:
            // binary 的 base64 内容不做变量替换（与 BodyEncoder 一致）。
            return
        case .raw(let text, _):
            _ = resolver.resolve(text)
        case .formUrlEncoded(let items):
            for item in items where item.isUsable {
                _ = resolver.resolve(item.key)
                _ = resolver.resolve(item.value)
            }
        case .multipart(let parts):
            for part in parts {
                switch part {
                case .text(let name, let value):
                    _ = resolver.resolve(name)
                    _ = resolver.resolve(value)
                case .file(let name, let path, _):
                    _ = resolver.resolve(name)
                    _ = resolver.resolve(path)
                }
            }
        }
    }
}
