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

/// multipart 文件片段引用的「项目目录之外」的文件（安全审计 M3）。
///
/// 由 `RequestPreparer.prepare` 在 `projectDirectory != nil` 时判定并返回（`RequestPreparation.externalFilePaths`）：
/// 路径经 `standardizedFileURL` + `resolvingSymlinksInPath` 规范化后不在项目目录下（含 `../` 穿越、符号链接指向外部）。
/// Core **不阻止**用户主动选择的合法外部文件（cURL `-F f=@/etc/hosts` 是正常用法）——由 App 侧拿这个列表做
/// 「将读取项目外文件：…（N 字节）」的发送前确认提示。
public struct ExternalFileReference: Equatable, Sendable {
    /// 规范化后的绝对路径（符号链接已解析成真实路径）。
    public var path: String
    /// 文件字节数（文件不存在 / 不是普通文件时为 nil）。
    public var byteCount: Int?
    /// multipart 字段名（变量已解析）。
    public var fieldName: String

    public init(path: String, byteCount: Int? = nil, fieldName: String = "") {
        self.path = path
        self.byteCount = byteCount
        self.fieldName = fieldName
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
    /// 准备过程中的校验 / 安全告警（**不拦发送**）：非法请求头被跳过、历史脱敏占位符被跳过、
    /// 脱敏后的 URL 敏感参数待补全等。界面可把它们当小字提示展示。
    public var warnings: [String]
    /// multipart 文件片段里引用了「项目目录之外」的文件（见 `ExternalFileReference`）。
    /// 传了 `projectDirectory` 时只列项目外的；没传（nil）时**保守地列出全部**文件片段（无法判断边界）。
    public var externalFilePaths: [ExternalFileReference]

    public init(
        method: HTTPMethod,
        url: URL,
        headers: [HeaderField] = [],
        body: Data? = nil,
        bodyFile: RequestBodyFile? = nil,
        unresolved: UnresolvedPlaceholders = UnresolvedPlaceholders(),
        notes: [String] = [],
        warnings: [String] = [],
        externalFilePaths: [ExternalFileReference] = []
    ) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.bodyFile = bodyFile
        self.unresolved = unresolved
        self.notes = notes
        self.warnings = warnings
        self.externalFilePaths = externalFilePaths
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
/// 变量作用域（优先级从高到低，见 `VariableScope`）：
/// 1. 请求级 `request.variables`（`APIRequest.variables`，始终生效）；
/// 2. `overrides`（运行时 context / 调用方覆盖变量）；
/// 3. 集合级 `collection.variables`（`inheritance` 传入）；
/// 4. 分组级 `group.variables`（由内向外，`inheritance` 传入）；
/// 5. 环境变量（`APIEnvironment.variableContext`：只取启用且 key 非空的条目）。
///
/// `inheritance`（`collection.inheritance(forRequestID:)`）给了时：
/// - 变量按上面五层合并（`VariableScope.mergedContext`）；
/// - 请求头 = 合并继承头（集合 → 外→内分组 → 请求自身，同名后者覆盖前者，disabled 跳过）；
/// - 认证 = 请求自己的 `auth` 不是 `.none` 用它，否则由近及远找分组 / 集合。
/// 不传 `inheritance` 时只有「请求级变量 > overrides > 环境变量」，行为与旧版一致。
///
/// `{{cred:<id>}}` 属于凭证命名空间：不走普通变量，交给 `credentialProvider`
///（没显式传时用 `credentials` 自动造一个，见 `CredentialPlaceholder`）；
/// 凭证缺失 / 解不开时原样保留并列进 `unresolved.credentials`。
///
/// 认证注入（`APIAuthRef.credentialRef(id)`）在变量解析之后做，见 `AuthInjector`：
/// 显式手写的同名请求头 / query 参数优先；凭证缺失记进 `unresolved.credentials`，不拦发送。
public enum RequestPreparer {

    /// 用环境 + 覆盖变量（context）+ 可选的集合 / 分组继承信息准备请求。
    ///
    /// - Parameters:
    ///   - overrides: 运行时 context / 调用方覆盖变量（高于集合 / 分组 / 环境变量，低于请求级 `request.variables`）。
    ///   - inheritance: 请求在集合树里的继承信息（`collection.inheritance(forRequestID:)`）；
    ///     nil = 不继承（旧行为）。
    ///   - credentialProvider: `{{cred:<id>}}` 占位符解析器（显式给了就用它，优先于 `credentials`）。
    ///   - credentials: 凭证来源（`CredentialVault` / `CredentialTable`）；同时用于占位符和认证注入。
    ///     一次 `prepare` 内部会用 `CredentialCache` 包一层：同一个 id 只向来源取一次（N3）。
    ///   - bodyStorageDirectory: 请求体落盘时用的目录（nil = 系统临时目录 `tRequest-request-body-cache/`）。
    ///   - projectDirectory: 项目根目录；给了时 `externalFilePaths` 只列项目目录外的 multipart 文件（M3）。
    public static func prepare(
        _ request: APIRequest,
        environment: APIEnvironment?,
        overrides: [String: String] = [:],
        inheritance: RequestInheritance? = nil,
        credentialProvider: VariableResolver.PlaceholderProvider? = nil,
        credentials: CredentialProviding? = nil,
        bodyStorageDirectory: URL? = nil,
        projectDirectory: URL? = nil
    ) throws -> RequestPreparation {
        let effectiveCredentials = CredentialCache.wrapping(credentials)
        let placeholderProvider = credentialProvider ?? CredentialPlaceholder.makeProvider(credentials: effectiveCredentials)
        let context = VariableScope.mergedContext(
            environment: environment,
            overrides: overrides,
            inheritance: inheritance,
            request: request
        )
        // 继承的请求头 / 认证合并进发送用的有效请求（不改原值）。
        let effectiveRequest = inheritance?.applying(to: request) ?? request
        return try prepare(
            effectiveRequest,
            resolver: VariableResolver(context: context, extraProvider: placeholderProvider),
            credentials: effectiveCredentials,
            bodyStorageDirectory: bodyStorageDirectory,
            projectDirectory: projectDirectory
        )
    }

    /// 用现成的变量字典准备请求（`HTTPClient.send(_:variables:...)` 走这条）。
    ///
    /// `variables` 当作 **context 层**（高于集合 / 分组变量，低于请求级 `request.variables`）；
    /// 给了 `inheritance` 时它的变量按 分组 → 集合 → `variables` → 请求级 合并，请求头 / 认证同上面的继承规则。
    public static func prepare(
        _ request: APIRequest,
        variables: [String: String],
        inheritance: RequestInheritance? = nil,
        credentialProvider: VariableResolver.PlaceholderProvider? = nil,
        credentials: CredentialProviding? = nil,
        bodyStorageDirectory: URL? = nil,
        projectDirectory: URL? = nil
    ) throws -> RequestPreparation {
        let effectiveCredentials = CredentialCache.wrapping(credentials)
        let placeholderProvider = credentialProvider ?? CredentialPlaceholder.makeProvider(credentials: effectiveCredentials)
        let context = VariableScope.mergedContext(
            environment: [:],
            inheritance: inheritance,
            context: variables,
            requestVariables: request.variables ?? []
        )
        let effectiveRequest = inheritance?.applying(to: request) ?? request
        return try prepare(
            effectiveRequest,
            resolver: VariableResolver(context: context, extraProvider: placeholderProvider),
            credentials: effectiveCredentials,
            bodyStorageDirectory: bodyStorageDirectory,
            projectDirectory: projectDirectory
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
    ///
    /// GraphQL 优先：`request.graphQL != nil` 时忽略 `request.body`（也不走 `BodyEncoder`），请求体改为
    /// `GraphQLRequestPreparer.makeBody` 产出的标准 GraphQL JSON（`{"query":...,"variables":{...},"operationName":...}`），
    /// 没显式写 `Content-Type` 时补 `application/json`（显式头保留）；`variables` 解析后非法 JSON 抛
    /// `GraphQLPreparationError`。`request.graphQL` 的优先级高于 `requestMode`（`.sse`）与 `body`，App 界面应互斥。
    ///
    /// WebSocket 模式（`request.requestMode == .websocket`）：URL 额外允许 `ws` / `wss`（`http` / `https` 照样接受，
    /// 由 `WebSocketClient` 映射成 `ws` / `wss` 再握手）；**请求体一律忽略**（不编码 `request.body` / `graphQL`、
    /// 不补 `Content-Type`、`externalFilePaths` 为空），方法归一成 `GET`（握手固定 GET）；变量 / 请求头 / 认证注入 /
    /// 继承 / 请求头校验与 HTTP 流程完全一致（全部进握手请求）。
    ///
    /// 安全检查（安全审计 M1 / L2 / M3）：
    /// - URL 只允许 `http` / `https` 协议（WebSocket 模式另加 `ws` / `wss`），其它（`file` / `ftp` / `gopher` / `data` …）
    ///   抛 `HTTPClientError.unsupportedScheme`（WebSocket 模式抛 `WebSocketPreparationError.unsupportedScheme`）；
    /// - 解析后的每个请求头（手写头、环境变量 / 脚本 env / `{{cred}}` 展开出来的、认证注入的、编码器补的 Content-Type）
    ///   统一过 `HTTPHeaderValidation`：非法的**跳过**并记进 `RequestPreparation.warnings`，不发送；
    ///   值为历史脱敏占位符（`••••`）的敏感头 / 敏感 query 参数同样跳过并记 warning（重放不带旧凭据也不发占位符）；
    /// - `projectDirectory` 给了时，把 multipart 文件片段里落在项目目录外的文件列进 `externalFilePaths`
    ///   （只报告不阻止，确认提示由 App 侧做）；不给时保守地列出全部文件片段。
    public static func prepare(
        _ request: APIRequest,
        resolver base: VariableResolver,
        credentials: CredentialProviding? = nil,
        bodyStorageDirectory: URL? = nil,
        projectDirectory: URL? = nil
    ) throws -> RequestPreparation {
        let diagnostics = VariableDiagnostics()
        var resolver = base
        resolver.diagnostics = diagnostics

        let rawURLString = resolver.resolve(request.url).trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: rawURLString) else {
            throw HTTPClientError.invalidURL(rawURLString)
        }
        // L2：URL 协议白名单。普通 / SSE 模式只允许 http / https；WebSocket 模式额外允许 ws / wss
        // （http / https 照样接受，`WebSocketClient` 握手前映射成 ws / wss）。
        if request.requestMode == .websocket {
            guard HTTPURLPolicy.isAllowedScheme(components.scheme, mode: .websocket) else {
                throw WebSocketPreparationError.unsupportedScheme(components.scheme ?? "")
            }
        } else {
            guard HTTPURLPolicy.isAllowedScheme(components.scheme) else {
                throw HTTPClientError.unsupportedScheme(components.scheme ?? "")
            }
        }

        var warnings: [String] = []
        func recordWarning(_ message: String) {
            if !warnings.contains(message) { warnings.append(message) }
        }

        // 追加 query 参数（保留 URL 里已经写死的参数）。
        // 解析后 key 变成空串的条目跳过（`key` 全是 `{{var}}` 且变量为空时不发 `?=value`）。
        // 敏感名 + 值为历史脱敏占位符（••••）的条目也跳过并记 warning（重放脱敏后的历史不把占位符发出去）。
        var extraQueryItems: [URLQueryItem] = []
        for item in request.queryItems where item.isUsable {
            let key = resolver.resolve(item.key)
            guard !key.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let value = resolver.resolve(item.value)
            if HistoryRedaction.isRedactedPlaceholder(name: key, value: value) {
                recordWarning("已跳过 query 参数「\(HTTPHeaderValidation.safeDisplay(key))」：值是历史脱敏占位符（\(HistoryRedaction.redactedValue)），请补上真实值")
                continue
            }
            extraQueryItems.append(URLQueryItem(name: key, value: value))
        }

        // 请求头（后写的覆盖先写的，不区分大小写）。
        // 解析后 key 变成空串的条目跳过：不发空名请求头，也不报错（`isUsable` 只看原始 key，见 KeyValueItem）。
        // M1：解析后的头统一过 HTTPHeaderValidation（防 CRLF 注入 / 非法头名）；非法的不发送，跳过并记 warning。
        var headers: [HeaderField] = []
        var hasExplicitContentType = false
        for item in request.headers where item.isUsable {
            let key = resolver.resolve(item.key).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let value = resolver.resolve(item.value)
            if HistoryRedaction.isRedactedPlaceholder(name: key, value: value) {
                recordWarning("已跳过请求头「\(HTTPHeaderValidation.safeDisplay(key))」：值是历史脱敏占位符（\(HistoryRedaction.redactedValue)），请补上真实值或改用凭证引用")
                continue
            }
            if let issue = HTTPHeaderValidation.issue(name: key, value: value) {
                recordWarning("已跳过非法请求头「\(HTTPHeaderValidation.safeDisplay(key))」：\(issue)")
                continue
            }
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

        // URL 里敏感 query 参数的值是脱敏占位符（历史重放 / 载入脱敏快照）时提示补全（不拦发送）。
        for item in components.queryItems ?? [] where HistoryRedaction.isRedactedPlaceholder(name: item.name, value: item.value ?? "") {
            recordWarning("URL 查询参数「\(HTTPHeaderValidation.safeDisplay(item.name))」的值是历史脱敏占位符（\(HistoryRedaction.redactedValue)），请补上真实值")
        }

        guard let url = components.url else {
            throw HTTPClientError.invalidURL(rawURLString)
        }

        // 请求体（编码器内部也会走同一个 resolver，所以其中的未定义变量同样会被收集）。
        // 小请求体留在内存；大请求体 / 含文件的 multipart / 大 base64 流式写到临时文件。
        // GraphQL 优先：`request.graphQL != nil` 时走 GraphQL over HTTP 的 JSON body（忽略 `request.body`），
        // query / variables / operationName 同样经 resolver 插值；variables 非法 JSON 直接抛 `GraphQLPreparationError`。
        // WebSocket 模式：忽略请求体（不发 HTTP body；`request.body` / `graphQL` 都不编码、不补 Content-Type、
        // 不参与诊断），模型里的 body 原样保留，切回 HTTP / GraphQL 还在。
        var bodyData: Data?
        var bodyFile: RequestBodyFile?
        let bodyDirectory = bodyStorageDirectory ?? RequestBodyFile.defaultDirectory()
        if request.requestMode == .websocket {
            // 不编码请求体。
        } else if let graphQL = request.graphQL {
            let built = try GraphQLRequestPreparer.makeBody(graphQL, resolver: resolver)
            bodyData = built.body
            if !hasExplicitContentType {
                setHeader(HeaderField(name: "Content-Type", value: built.contentType), in: &headers)
            }
        } else if let encoded = try BodyEncoder.encodeForUpload(
            request.body,
            resolver: resolver,
            directory: bodyDirectory,
            binaryFileBaseDirectory: projectDirectory?.appendingPathComponent(ProjectTemplates.Directory.local, isDirectory: true)
        ) {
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

        // 最终统一校验（覆盖认证注入、编码器补的 Content-Type 等所有来源）：非法头一律不发。
        var validatedHeaders: [HeaderField] = []
        for header in headers {
            if HistoryRedaction.isRedactedPlaceholder(name: header.name, value: header.value) {
                recordWarning("已跳过请求头「\(HTTPHeaderValidation.safeDisplay(header.name))」：值是历史脱敏占位符（\(HistoryRedaction.redactedValue)），请补上真实值或改用凭证引用")
                continue
            }
            if let issue = HTTPHeaderValidation.issue(name: header.name, value: header.value) {
                recordWarning("已跳过非法请求头「\(HTTPHeaderValidation.safeDisplay(header.name))」：\(issue)")
                continue
            }
            setHeader(header, in: &validatedHeaders)
        }
        headers = validatedHeaders

        var unresolvedCredentials = diagnostics.unresolvedCredentials
        for id in authOutcome.unresolvedCredentials where !unresolvedCredentials.contains(id) {
            unresolvedCredentials.append(id)
        }

        // WebSocket 模式忽略请求体：不列 multipart 外部文件（根本没发 body）。
        let externalFilePaths = request.requestMode == .websocket
            ? []
            : collectExternalFileReferences(
                request.body,
                resolver: resolver,
                projectDirectory: projectDirectory
            )

        return RequestPreparation(
            // WebSocket 握手固定 GET（请求上原来的方法不影响握手；不改模型里的 method）。
            method: request.requestMode == .websocket ? .get : request.method,
            url: url,
            headers: headers,
            body: bodyData,
            bodyFile: bodyFile,
            unresolved: UnresolvedPlaceholders(
                variables: diagnostics.unresolvedVariables,
                credentials: unresolvedCredentials
            ),
            notes: authOutcome.notes,
            warnings: warnings,
            externalFilePaths: externalFilePaths
        )
    }

    /// 只做占位符诊断：不编码请求体字节、不读 multipart 文件、不发请求、**不解密凭证**。
    ///
    /// 给界面实时提示「未定义变量 / 未解析凭证」用（例如当前草稿 + 当前环境）。扫描的字段与
    /// `prepare` 一致：URL、启用的 query 的 key/value、启用的请求头 key/value、请求体里会被替换的文本，
    /// 以及 `request.auth` 引用的凭证在不在。
    ///
    /// 凭证只看「在不在 / 类型能不能注入」：
    /// - 推荐传 `presence:`（`CredentialPresenceTable(summaries: model.credentialSummaries)`，纯内存、不解密）；
    /// - `credentials:` 是兼容旧调用的重载，它会调 `credential(id:)` → 读 vault 文件 + AES-GCM 解密，
    ///   界面热路径**不要**用它（每次重绘解密一次，见 `docs/MEMORY.md` §3.2 N3）。
    public static func diagnose(
        _ request: APIRequest,
        environment: APIEnvironment? = nil,
        overrides: [String: String] = [:],
        inheritance: RequestInheritance? = nil,
        credentialProvider: VariableResolver.PlaceholderProvider? = nil,
        presence: CredentialPresenceProviding? = nil,
        credentials: CredentialProviding? = nil
    ) -> UnresolvedPlaceholders {
        let placeholderProvider = credentialProvider
            ?? CredentialPlaceholder.makePresenceProvider(presence: presence)
            ?? CredentialPlaceholder.makeProvider(credentials: credentials)
        let context = VariableScope.mergedContext(
            environment: environment,
            overrides: overrides,
            inheritance: inheritance,
            request: request
        )
        // 继承的请求头 / 认证也算诊断范围（和 prepare 一致）。
        let effectiveRequest = inheritance?.applying(to: request) ?? request
        return diagnose(
            effectiveRequest,
            resolver: VariableResolver(context: context, extraProvider: placeholderProvider),
            presence: presence,
            credentials: credentials
        )
    }

    /// 用现成的变量字典做占位符诊断（`variables` 当作 context 层，请求级 `request.variables` 覆盖它）。
    public static func diagnose(
        _ request: APIRequest,
        variables: [String: String],
        inheritance: RequestInheritance? = nil,
        credentialProvider: VariableResolver.PlaceholderProvider? = nil,
        presence: CredentialPresenceProviding? = nil,
        credentials: CredentialProviding? = nil
    ) -> UnresolvedPlaceholders {
        let placeholderProvider = credentialProvider
            ?? CredentialPlaceholder.makePresenceProvider(presence: presence)
            ?? CredentialPlaceholder.makeProvider(credentials: credentials)
        let context = VariableScope.mergedContext(
            environment: [:],
            inheritance: inheritance,
            context: variables,
            requestVariables: request.variables ?? []
        )
        let effectiveRequest = inheritance?.applying(to: request) ?? request
        return diagnose(
            effectiveRequest,
            resolver: VariableResolver(context: context, extraProvider: placeholderProvider),
            presence: presence,
            credentials: credentials
        )
    }

    /// 用现成的 `VariableResolver` 做占位符诊断。
    public static func diagnose(
        _ request: APIRequest,
        resolver: VariableResolver,
        presence: CredentialPresenceProviding? = nil,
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
        if request.requestMode == .websocket {
            // WebSocket 模式忽略请求体（prepare 不编码 body / graphQL）：诊断也不扫 body，与 prepare 一致。
        } else if let graphQL = request.graphQL {
            // GraphQL 模式扫描 query / variables / operationName（与 prepare 的解析范围一致）；忽略 request.body。
            _ = resolver.resolve(graphQL.query)
            _ = resolver.resolve(graphQL.variables)
            _ = resolver.resolve(graphQL.operationName)
        } else {
            scanBody(request.body, resolver: resolver)
        }

        // 认证引用：只看凭证在不在（不解密，不碰主密钥）。`presence` 优先；没给才退回会解密的旧路径。
        let unresolvedAuth: [String]
        if let presence {
            unresolvedAuth = AuthInjector.unresolvedCredentialIDs(auth: request.auth, presence: presence)
        } else {
            unresolvedAuth = AuthInjector.inject(auth: request.auth, credentials: credentials).unresolvedCredentials
        }
        var unresolvedCredentials = diagnostics.unresolvedCredentials
        for id in unresolvedAuth where !unresolvedCredentials.contains(id) {
            unresolvedCredentials.append(id)
        }

        return UnresolvedPlaceholders(
            variables: diagnostics.unresolvedVariables,
            credentials: unresolvedCredentials
        )
    }

    // MARK: - 内部工具

    /// multipart 文件片段 → 项目目录外文件的列表（规范化路径 + 大小 + 字段名）。
    ///
    /// - `projectDirectory != nil`：解析符号链接后的真实路径不在项目目录内（含 `../` 穿越、软链指到外面）才算外部；
    /// - `projectDirectory == nil`：没有边界可比，保守地把**全部**文件片段列出来（App 侧接上项目目录后才会收窄）。
    static func collectExternalFileReferences(
        _ body: RequestBody,
        resolver: VariableResolver,
        projectDirectory: URL?
    ) -> [ExternalFileReference] {
        guard case .multipart(let parts) = body else { return [] }
        let references = BodyEncoder.multipartFileReferences(parts: parts, resolver: resolver)
        guard !references.isEmpty else { return [] }
        let projectRoot = projectDirectory?.standardizedFileURL.resolvingSymlinksInPath().path
        var result: [ExternalFileReference] = []
        for reference in references {
            if let projectRoot, isPath(reference.resolvedURL.path, inside: projectRoot) { continue }
            result.append(ExternalFileReference(
                path: reference.resolvedURL.path,
                byteCount: reference.byteCount,
                fieldName: reference.fieldName
            ))
        }
        return result
    }

    /// `path` 是否在 `root` 目录内（都应是已标准化的绝对路径；`root` 自身也算在内）。
    static func isPath(_ path: String, inside root: String) -> Bool {
        if path == root { return true }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix)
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
        case .none, .binary, .binaryFile:
            // binary / binaryFile 的内容（base64 / 项目文件）不做变量替换（与 BodyEncoder 一致）。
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
