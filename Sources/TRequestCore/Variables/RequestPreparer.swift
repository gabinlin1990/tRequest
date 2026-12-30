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
    /// 最终的请求体字节；没有请求体、或请求体落盘（见 `bodyFile`）时为 nil。
    public var body: Data?
    /// 落盘的请求体文件（大请求体 / 含文件的 multipart / 大 base64；`HTTPClient` 用 `uploadTask(with:fromFile:)` 发）。
    /// 与 `body` 二选一：两者不会同时非 nil。文件在最后一个引用释放或上传结束时删除。
    public var bodyFile: RequestBodyFile?
    /// 没解析出来的占位符。
    public var unresolved: UnresolvedPlaceholders
    /// 准备过程的提示（例如：请求里手写了同名请求头，认证注入被跳过）。
    public var notes: [String]

    public init(
        method: HTTPMethod,
        url: URL,
        headers: [HeaderField] = [],
        body: Data? = nil,
        bodyFile: RequestBodyFile? = nil,
        unresolved: UnresolvedPlaceholders = UnresolvedPlaceholders(),
        notes: [String] = []
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.bodyFile = bodyFile
        self.unresolved = unresolved
        self.notes = notes
    }

    /// 请求体字节数（内存 `body` 或落盘文件，没有请求体时为 0）。
    public var bodyByteCount: Int {
        body?.count ?? bodyFile?.byteCount ?? 0
    }

    /// 请求体是否落盘（`bodyFile != nil`）。
    public var isBodyFileBacked: Bool { bodyFile != nil }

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
    ///
    /// 请求体落盘（`bodyFile != nil`）时这里不设 `httpBody`——`HTTPClient` 会用
    /// `uploadTask(with:fromFile:)` 直接从文件发；调用方自己发的话请按 `bodyFile?.fileURL` 走 uploadTask。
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
///（没显式传时用 `credentials` 自动造一个，见 `CredentialPlaceholder`）；
/// 凭证缺失 / 解不开时原样保留并列进 `unresolved.credentials`。
///
/// 认证注入（`APIAuthRef.credentialRef(id)`）在变量解析之后做，见 `AuthInjector`：
/// 显式手写的同名请求头 / query 参数优先；凭证缺失记进 `unresolved.credentials`，不拦发送。
public enum RequestPreparer {

    /// 用环境 + 覆盖变量准备请求。
    ///
    /// - Parameters:
    ///   - credentialProvider: `{{cred:<id>}}` 占位符解析器（显式给了就用它，优先于 `credentials`）。
    ///   - credentials: 凭证来源（`CredentialVault` / `CredentialTable`）；同时用于占位符和认证注入。
    ///   - bodyStorageDirectory: 请求体落盘时的临时目录（nil = 系统临时目录 `tRequest-request-body-cache/`）。
    public static func prepare(
        _ request: APIRequest,
        environment: APIEnvironment?,
        overrides: [String: String] = [:],
        credentialProvider: VariableResolver.PlaceholderProvider? = nil,
        credentials: CredentialProviding? = nil,
        bodyStorageDirectory: URL? = nil
    ) throws -> RequestPreparation {
        let placeholderProvider = credentialProvider ?? CredentialPlaceholder.makeProvider(credentials: credentials)
        return try prepare(
            request,
            resolver: VariableResolver(context: mergedContext(environment: environment, overrides: overrides),
                                       extraProvider: placeholderProvider),
            credentials: credentials,
            bodyStorageDirectory: bodyStorageDirectory
        )
    }

    /// 用现成的变量字典准备请求（`HTTPClient.send(_:variables:...)` 走这条）。
    public static func prepare(
        _ request: APIRequest,
        variables: [String: String],
        credentialProvider: VariableResolver.PlaceholderProvider? = nil,
        credentials: CredentialProviding? = nil,
        bodyStorageDirectory: URL? = nil
    ) throws -> RequestPreparation {
        let placeholderProvider = credentialProvider ?? CredentialPlaceholder.makeProvider(credentials: credentials)
        return try prepare(
            request,
            resolver: VariableResolver(context: variables, extraProvider: placeholderProvider),
            credentials: credentials,
            bodyStorageDirectory: bodyStorageDirectory
        )
    }

    /// 用现成的 `VariableResolver` 准备请求；解析过程中没解析出来的占位符会被收集起来。
    ///
    /// `credentials` 用来做认证注入（`request.auth` 引用的凭证按 id 取）；nil 时不注入，
    /// 引用了凭证的请求会记进 `unresolved.credentials`。
    ///
    /// 请求体走 `BodyEncoder.encodeForUpload`：小请求体进 `body: Data`，大请求体 / 含文件的 multipart /
    /// 大 base64 落盘到 `bodyStorageDirectory`（nil = 系统临时目录）下的 `bodyFile`，由 `HTTPClient` 用
    /// `uploadTask(with:fromFile:)` 发。
    public static func prepare(
        _ request: APIRequest,
        resolver base: VariableResolver,
        credentials: CredentialProviding? = nil,
        bodyStorageDirectory: URL? = nil
    ) throws -> RequestPreparation {
        let diagnostics = VariableDiagnostics()
        var resolver = base
        resolver.diagnostics = diagnostics

        let rawURLString = resolver.resolve(request.url).trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: rawURLString) else {
            throw HTTPClientError.invalidURL(rawURLString)
        }

        // 追加 query 参数（保留 URL 里已经写死的参数）。
        // 解析后 key 变成空串的条目跳过（`key` 全是 `{{var}}` 且变量为空时不发 `?=value`）。
        let extraQueryItems = request.queryItems.compactMap { item -> URLQueryItem? in
            guard item.isUsable else { return nil }
            let key = resolver.resolve(item.key)
            guard !key.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            let value = resolver.resolve(item.value)
            return URLQueryItem(name: key, value: value)
        }

        // 请求头（后写的覆盖先写的，不区分大小写）。
        // 解析后 key 变成空串的条目跳过：不发空名请求头，也不报错（`isUsable` 只看原始 key，见 KeyValueItem）。
        var headers: [HeaderField] = []
        var hasExplicitContentType = false
        for item in request.headers where item.isUsable {
            let key = resolver.resolve(item.key).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let value = resolver.resolve(item.value)
            if key.caseInsensitiveCompare("Content-Type") == .orderedSame {
                hasExplicitContentType = true
            }
            setHeader(HeaderField(name: key, value: value), in: &headers)
        }

        // 认证注入（在 URL / 请求头变量解析之后：比较的是最终名字；显式同名头 / 参数优先）。
        let authOutcome = AuthInjector.inject(
            auth: request.auth,
            headers: headers,
            queryItems: extraQueryItems,
            credentials: credentials
        )
        headers = authOutcome.headers

        let mergedQueryItems = (components.queryItems ?? []) + authOutcome.queryItems
        if !mergedQueryItems.isEmpty {
            components.queryItems = mergedQueryItems
        }

        guard let url = components.url else {
            throw HTTPClientError.invalidURL(rawURLString)
        }

        // 请求体（编码器内部也会走同一个 resolver，所以其中的未定义变量同样会被收集）。
        // 小请求体留在内存；大请求体 / 含文件的 multipart / 大 base64 流式写到临时文件。
        var bodyData: Data?
        var bodyFile: RequestBodyFile?
        let bodyDirectory = bodyStorageDirectory ?? RequestBodyFile.defaultDirectory()
        if let encoded = try BodyEncoder.encodeForUpload(request.body, resolver: resolver, directory: bodyDirectory) {
            switch encoded.storage {
            case .memory(let data):
                bodyData = data
            case .file(let file):
                bodyFile = file
            }
            if !hasExplicitContentType, let contentType = encoded.contentType {
                setHeader(HeaderField(name: "Content-Type", value: contentType), in: &headers)
            }
        }

        var unresolvedCredentials = diagnostics.unresolvedCredentials
        for id in authOutcome.unresolvedCredentials where !unresolvedCredentials.contains(id) {
            unresolvedCredentials.append(id)
        }

        return RequestPreparation(
            method: request.method,
            url: url,
            headers: headers,
            body: bodyData,
            bodyFile: bodyFile,
            unresolved: UnresolvedPlaceholders(
                variables: diagnostics.unresolvedVariables,
                credentials: unresolvedCredentials
            ),
            notes: authOutcome.notes
        )
    }

    /// 只做占位符诊断：不编码请求体字节、不读 multipart 文件、不发请求、不解密凭证以外的任何东西。
    ///
    /// 给界面实时提示「未定义变量 / 未解析凭证」用（例如当前草稿 + 当前环境）。扫描的字段与
    /// `prepare` 一致：URL、启用的 query 的 key/value、启用的请求头 key/value、请求体里会被替换的文本，
    /// 以及 `request.auth` 引用的凭证在不在。
    public static func diagnose(
        _ request: APIRequest,
        environment: APIEnvironment? = nil,
        overrides: [String: String] = [:],
        credentialProvider: VariableResolver.PlaceholderProvider? = nil,
        credentials: CredentialProviding? = nil
    ) -> UnresolvedPlaceholders {
        let placeholderProvider = credentialProvider ?? CredentialPlaceholder.makeProvider(credentials: credentials)
        return diagnose(
            request,
            resolver: VariableResolver(context: mergedContext(environment: environment, overrides: overrides),
                                       extraProvider: placeholderProvider),
            credentials: credentials
        )
    }

    /// 用现成的变量字典做占位符诊断。
    public static func diagnose(
        _ request: APIRequest,
        variables: [String: String],
        credentialProvider: VariableResolver.PlaceholderProvider? = nil,
        credentials: CredentialProviding? = nil
    ) -> UnresolvedPlaceholders {
        let placeholderProvider = credentialProvider ?? CredentialPlaceholder.makeProvider(credentials: credentials)
        return diagnose(
            request,
            resolver: VariableResolver(context: variables, extraProvider: placeholderProvider),
            credentials: credentials
        )
    }

    /// 用现成的 `VariableResolver` 做占位符诊断。
    public static func diagnose(
        _ request: APIRequest,
        resolver: VariableResolver,
        credentials: CredentialProviding? = nil
    ) -> UnresolvedPlaceholders {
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

        // 认证引用：只看凭证在不在（不解密，不碰主密钥以外的东西）。
        let auth = AuthInjector.inject(auth: request.auth, credentials: credentials)
        var unresolvedCredentials = diagnostics.unresolvedCredentials
        for id in auth.unresolvedCredentials where !unresolvedCredentials.contains(id) {
            unresolvedCredentials.append(id)
        }

        return UnresolvedPlaceholders(
            variables: diagnostics.unresolvedVariables,
            credentials: unresolvedCredentials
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
