import Foundation

// MARK: - 导入结果模型

/// 文档级 `tags` 里声明的标签（名称 + 描述）。
public struct OpenAPITagInfo: Hashable, Sendable {
    public let name: String
    public let description: String?

    public init(name: String, description: String? = nil) {
        self.name = name
        self.description = description
    }
}

/// `servers` 里的一项：`url` 是变量按 `default` 替换后的地址，`rawURL` 是原文。
public struct OpenAPIServerInfo: Hashable, Sendable {
    public let url: String
    public let rawURL: String
    public let description: String?
    /// 服务器变量名 → 解析后的值（`variables.<name>.default`）。
    public let variables: [String: String]

    public init(url: String, rawURL: String, description: String? = nil, variables: [String: String] = [:]) {
        self.url = url
        self.rawURL = rawURL
        self.description = description
        self.variables = variables
    }
}

/// OpenAPI 导入结果：按 `tags` 分组的集合 + 警告 / 错误（不 throw）。
///
/// - `collections`：每个 tag 一个 `CollectionGroup`（按文档 `tags` 顺序，未声明的 tag 按首次出现顺序，无 tag 的归「未分组」放在最后）；
///   集合里的 `.request` 就是导入出来的 `APIRequest`（路径参数 `{id}` 已转成 `{{id}}`）。
/// - `errors` 非空时 `isSuccess == false`、`collections` 为空（错误结构，调用方不用 try/catch）。
/// - `warnings` 全是可继续的中文提示：跳过的扩展字段、需要手动配的认证、不支持的参数位置等。
public struct OpenAPIImportResult: Sendable {
    public let title: String
    public let version: String
    /// "3.0" / "3.1" / "3.x"（未验证的 3.x 小版本）/ "2.0"（Swagger 尽力而为转换）。
    public let specVersion: String?
    public let servers: [OpenAPIServerInfo]
    public let tags: [OpenAPITagInfo]
    public let collections: [CollectionGroup]
    public let warnings: [String]
    public let errors: [String]

    public init(
        title: String = "",
        version: String = "",
        specVersion: String? = nil,
        servers: [OpenAPIServerInfo] = [],
        tags: [OpenAPITagInfo] = [],
        collections: [CollectionGroup] = [],
        warnings: [String] = [],
        errors: [String] = []
    ) {
        self.title = title
        self.version = version
        self.specVersion = specVersion
        self.servers = servers
        self.tags = tags
        self.collections = collections
        self.warnings = warnings
        self.errors = errors
    }

    public var isSuccess: Bool { errors.isEmpty }

    /// 第一个服务器地址（变量已按 default 替换）。
    public var baseURL: String? { servers.first?.url }

    /// 导入出来的请求总数。
    public var requestCount: Int {
        collections.reduce(0) { $0 + $1.flattenedRequests().count }
    }

    static func failure(_ message: String, warnings: [String] = []) -> OpenAPIImportResult {
        OpenAPIImportResult(warnings: warnings, errors: [message])
    }
}

// MARK: - 导入入口

/// OpenAPI 3.0 / 3.1（以及 Swagger 2.0 尽力而为）→ tRequest 集合的导入器（纯逻辑，不抛错）。
///
/// 处理策略：
/// - **路径**：`/pets/{petId}` → `/pets/{{petId}}`（变量占位，方便用环境变量填）；请求 URL = `servers[0].url`（操作 / 路径级 servers 优先）拼接路径；
/// - **参数**：`in: query` → `queryItems`，`in: header` → `headers`（值取 example → examples → schema.example / default / enum / const，否则空串）；
///   `in: path` 由路径占位表达（不额外生成条目）；`in: cookie` 跳过并 warning；`Authorization` / `Proxy-Authorization` / `Cookie` 头参数跳过并 warning；
/// - **请求体**：按 Content-Type 优先级只取一个 —— 含 `json` 的 → raw JSON（有 example 用 example，否则按 schema 生成最小示例；都没有给 `{}`），
///   `application/x-www-form-urlencoded` → 表单（schema properties），`multipart/form-data` → multipart（`format: binary` 的字段转成文件分片、路径留空），
///   `application/octet-stream` → 空二进制，其余 → raw 文本；其它 Content-Type 跳过并 warning；
/// - **分组**：按操作 `tags` 的第一个 tag 归组，无 tag 归「未分组」；
/// - **认证**：`security`（操作级优先，否则文档级）只产出 warning（提示手动配凭证引用 / 环境变量），**绝不写入任何凭证**，`auth` 保持 `.none`；
/// - **容错**：本地 `$ref`（`#/components/...`）解析（深度上限 + 环检测），外部 `$ref` / 无法解析给 warning；`x-…` 扩展字段跳过并汇总 warning。
public enum OpenAPIImporter {

    /// 导入一段 JSON 或 YAML 文本。
    public static func importSpec(_ text: String) -> OpenAPIImportResult {
        var trimmed = text
        if trimmed.hasPrefix("\u{FEFF}") { trimmed.removeFirst() }
        let stripped = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else {
            return .failure("内容为空：没有可导入的 OpenAPI 文档")
        }

        var rootValue: OpenAPIValue
        var parseWarnings: [String] = []

        let firstChar = stripped.first { !$0.isWhitespace }
        if firstChar == "{" || firstChar == "[" {
            let json = OpenAPIJSON.parse(stripped)
            if let value = json.value {
                rootValue = value
            } else {
                return .failure("JSON 解析失败：\(json.error ?? "无效的 JSON")")
            }
        } else {
            let yaml = MiniYAML.parse(stripped)
            if let error = yaml.error {
                return .failure("YAML 解析失败（第 \(error.line) 行）：\(error.message)")
            }
            guard let value = yaml.value else {
                return .failure("YAML 解析失败：没有得到有效内容")
            }
            rootValue = value
            parseWarnings = yaml.warnings
        }
        return importValue(rootValue, initialWarnings: parseWarnings)
    }

    /// 导入文件数据（要求 UTF-8）。
    public static func importSpec(data: Data) -> OpenAPIImportResult {
        guard let text = String(data: data, encoding: .utf8) else {
            return .failure("文件不是有效的 UTF-8 文本，无法读取")
        }
        return importSpec(text)
    }

    /// 导入已经解析成 `OpenAPIValue` 的文档。
    static func importValue(_ rootValue: OpenAPIValue, initialWarnings: [String] = []) -> OpenAPIImportResult {
        guard rootValue.objectMembers != nil else {
            return .failure("OpenAPI 文档的根节点必须是一个对象")
        }
        var document = rootValue
        var specVersion = ""
        var preWarnings = initialWarnings

        if let openapi = rootValue.string("openapi") {
            let value = openapi.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("3.0") {
                specVersion = "3.0"
            } else if value.hasPrefix("3.1") {
                specVersion = "3.1"
            } else if value.hasPrefix("3.") {
                specVersion = "3.x"
                preWarnings.append("未验证的 OpenAPI 版本「\(value)」，已按 3.0 兼容方式读取")
            } else {
                return .failure("不支持的 OpenAPI 版本「\(value)」：仅支持 3.0.x 与 3.1.x", warnings: preWarnings)
            }
        } else if let swagger = rootValue.string("swagger") {
            let value = swagger.trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("2") else {
                return .failure("不支持的 Swagger 版本「\(value)」：仅支持 Swagger 2.0（尽力而为）与 OpenAPI 3.0 / 3.1", warnings: preWarnings)
            }
            specVersion = "2.0"
            preWarnings.append("检测到 Swagger 2.0 文档，已按尽力而为方式转换为 OpenAPI 3 结构（部分特性可能不完整）")
            var normalizer = Swagger2Normalizer(root: rootValue)
            document = normalizer.normalize()
            preWarnings.append(contentsOf: normalizer.warnings)
        } else {
            return .failure("不是有效的 OpenAPI 文档：缺少 openapi 字段（需要 3.0.x 或 3.1.x）", warnings: preWarnings)
        }

        let processor = OpenAPIImportProcessor(root: document, initialWarnings: preWarnings, specVersion: specVersion)
        return processor.run()
    }
}

// MARK: - 处理器

final class OpenAPIImportProcessor {

    let root: OpenAPIValue
    var warnings: [String]
    let specVersion: String
    var extensionCount = 0
    var extensionKeys: [String] = []
    let maxSchemaDepth = 32

    init(root: OpenAPIValue, initialWarnings: [String], specVersion: String) {
        self.root = root
        self.warnings = initialWarnings
        self.specVersion = specVersion
    }

    func warn(_ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
    }

    // MARK: 主流程

    func run() -> OpenAPIImportResult {
        collectExtensions(from: root)

        let info = root.member("info")
        var title = info?.string("title")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var version = info?.string("version")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if info == nil { warn("缺少 info 字段，已使用默认标题与版本号") }
        if title.isEmpty { title = "Imported API" }
        if version.isEmpty { version = "1.0.0" }

        let servers = parseServers(root.array("servers"), context: "servers")
        let tags = parseTags(root.array("tags"))

        guard let pathsValue = root.member("paths"), let paths = pathsValue.objectMembers else {
            return OpenAPIImportResult(
                title: title,
                version: version,
                specVersion: specVersion,
                servers: servers,
                tags: tags,
                collections: [],
                warnings: finalWarnings(),
                errors: ["缺少 paths 字段（或 paths 不是对象），没有可导入的接口"]
            )
        }

        var pending: [(tag: String, request: APIRequest)] = []
        let declaredTags = tags.map(\.name)
        let baseURL = servers.first?.url

        if servers.isEmpty {
            warn("文档没有定义 servers，请求 URL 只包含路径（发送前请补全域名或用环境变量）")
        }

        for pathMember in paths {
            let pathKey = pathMember.key
            if pathKey.lowercased().hasPrefix("x-") { continue }
            guard pathKey.hasPrefix("/") else {
                warn("paths 里的键「\(pathKey)」不是以 / 开头的路径，已跳过")
                continue
            }
            guard pathMember.value.objectMembers != nil else {
                warn("路径「\(pathKey)」的定义不是对象，已跳过")
                continue
            }
            let pathItem = deref(pathMember.value)
            let pathParameters = pathItem.array("parameters") ?? []
            let pathServers = parseServers(pathItem.array("servers"), context: "路径「\(pathKey)」的 servers")
            let pathBase = pathServers.first?.url ?? baseURL
            let convertedPath = Self.convertPathTemplates(pathKey)

            for opMember in pathItem.objectMembers ?? [] {
                let methodKey = opMember.key.lowercased()
                guard ["get", "put", "post", "delete", "options", "head", "patch", "trace"].contains(methodKey) else { continue }
                if methodKey == "trace" {
                    warn("不支持 TRACE 方法，已跳过：TRACE \(pathKey)")
                    continue
                }
                guard let method = HTTPMethod(rawValue: methodKey.uppercased()) else { continue }
                guard opMember.value.objectMembers != nil else {
                    warn("操作「\(methodKey.uppercased()) \(pathKey)」的定义不是对象，已跳过")
                    continue
                }
                let operation = opMember.value
                let opServers = parseServers(operation.array("servers"), context: "\(methodKey.uppercased()) \(pathKey) 的 servers")
                let base = opServers.first?.url ?? pathBase
                let request = buildRequest(
                    method: method,
                    path: pathKey,
                    convertedPath: convertedPath,
                    operation: operation,
                    pathParameters: pathParameters,
                    baseURL: base
                )
                let tag = primaryTag(of: operation)
                pending.append((tag, request))
            }
        }

        // 按 tag 组装集合：先按文档声明的 tags 顺序，再按首次出现的顺序
        var tagOrder: [String] = []
        let pendingTags = Set(pending.map(\.tag))
        for declared in declaredTags where pendingTags.contains(declared) {
            if !tagOrder.contains(declared) { tagOrder.append(declared) }
        }
        for item in pending where !tagOrder.contains(item.tag) {
            tagOrder.append(item.tag)
        }
        var collections: [CollectionGroup] = []
        for tag in tagOrder {
            let items = pending.filter { $0.tag == tag }.map { CollectionItem.request($0.request) }
            collections.append(CollectionGroup(name: tag, items: items))
        }

        return OpenAPIImportResult(
            title: title,
            version: version,
            specVersion: specVersion,
            servers: servers,
            tags: tags,
            collections: collections,
            warnings: finalWarnings(),
            errors: []
        )
    }

    func finalWarnings() -> [String] {
        var out = warnings
        if extensionCount > 0 {
            let shown = extensionKeys.prefix(16).joined(separator: "、")
            let suffix = extensionKeys.count > 16 ? " 等" : ""
            let line = "已跳过 \(extensionCount) 处非标准扩展字段（x-…）：\(shown)\(suffix)"
            if !out.contains(line) { out.append(line) }
        }
        return out
    }

    // MARK: info / servers / tags

    func parseTags(_ list: [OpenAPIValue]?) -> [OpenAPITagInfo] {
        guard let list else { return [] }
        var result: [OpenAPITagInfo] = []
        for item in list {
            guard let name = item.string("name")?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
            result.append(OpenAPITagInfo(name: name, description: item.string("description")))
        }
        return result
    }

    func parseServers(_ list: [OpenAPIValue]?, context: String) -> [OpenAPIServerInfo] {
        guard let list else { return [] }
        var result: [OpenAPIServerInfo] = []
        for item in list {
            guard item.objectMembers != nil else { continue }
            let rawURL = item.string("url")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if rawURL.isEmpty {
                warn("\(context) 里有一项缺少 url，已跳过")
                continue
            }
            var resolved = rawURL
            var variables: [String: String] = [:]
            if let vars = item.object("variables") {
                for variable in vars {
                    let token = "{\(variable.key)}"
                    if let defaultValue = variable.value.member("default") {
                        let text = defaultValue.exampleText ?? ""
                        variables[variable.key] = text
                        resolved = resolved.replacingOccurrences(of: token, with: text)
                    } else if resolved.contains(token) {
                        warn("服务器地址「\(rawURL)」里的变量「\(variable.key)」没有 default，已保留为占位符")
                        variables[variable.key] = "{{\(variable.key)}}"
                        resolved = resolved.replacingOccurrences(of: token, with: "{{\(variable.key)}}")
                    }
                }
            }
            // 未声明的 {x} 模板 → {{x}} 占位符
            resolved = Self.convertTemplates(resolved, warn: { [weak self] name in
                self?.warn("服务器地址「\(rawURL)」里的模板变量「\(name)」未在 variables 里声明，已转为变量占位符")
            })
            let lower = resolved.lowercased()
            if !lower.hasPrefix("http://"), !lower.hasPrefix("https://") {
                warn("服务器地址「\(rawURL)」不是 http/https 绝对地址，导入后的请求 URL 可能不完整")
            }
            result.append(OpenAPIServerInfo(
                url: resolved,
                rawURL: rawURL,
                description: item.string("description"),
                variables: variables
            ))
        }
        return result
    }

    /// 把 `{name}` 模板转成 `{{name}}` 占位符（已经写成 `{{name}}` 的不动）。
    static func convertTemplates(_ text: String, warn: ((String) -> Void)? = nil) -> String {
        let chars = Array(text)
        var result = ""
        var i = 0
        while i < chars.count {
            if chars[i] == "{", i + 1 < chars.count, chars[i + 1] == "{" {
                result.append("{"); result.append("{"); i += 2
                continue
            }
            if chars[i] == "{" {
                if let close = firstClosingBrace(in: chars, from: i + 1) {
                    let inner = String(chars[(i + 1)..<close])
                    let name = inner.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty, !name.contains("{"), !name.contains("}"), !name.contains("/") {
                        warn?(name)
                        result += "{{" + name + "}}"
                        i = close + 1
                        continue
                    }
                }
            }
            result.append(chars[i])
            i += 1
        }
        return result
    }

    /// 路径模板 `/pets/{petId}` → `/pets/{{petId}}`。
    static func convertPathTemplates(_ path: String) -> String {
        convertTemplates(path, warn: nil)
    }

    static func firstClosingBrace(in chars: [Character], from start: Int) -> Int? {
        var i = start
        while i < chars.count {
            if chars[i] == "}" { return i }
            if chars[i] == "{" { return nil }
            if chars[i] == "/" { return nil }
            i += 1
        }
        return nil
    }

    // MARK: 操作 → 请求

    func primaryTag(of operation: OpenAPIValue) -> String {
        if let tags = operation.array("tags") {
            for tag in tags {
                if let name = tag.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    return name
                }
            }
        }
        return "未分组"
    }

    func buildRequest(
        method: HTTPMethod,
        path: String,
        convertedPath: String,
        operation: OpenAPIValue,
        pathParameters: [OpenAPIValue],
        baseURL: String?
    ) -> APIRequest {
        let label = "\(method.rawValue) \(path)"
        let summary = operation.string("summary")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let operationId = operation.string("operationId")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = !summary.isEmpty ? summary : (!operationId.isEmpty ? operationId : label)

        // URL
        let suffix = convertedPath.hasPrefix("/") ? convertedPath : "/" + convertedPath
        let url: String
        if let base = baseURL, !base.isEmpty {
            let trimmedBase = base.hasSuffix("/") ? String(base.dropLast()) : base
            if trimmedBase.isEmpty {
                url = suffix
            } else if trimmedBase.hasSuffix("/") {
                url = trimmedBase + String(suffix.dropFirst())
            } else {
                url = trimmedBase + suffix
            }
        } else {
            url = suffix
        }

        // 参数
        var queryItems: [KeyValueItem] = []
        var headers: [KeyValueItem] = []
        let merged = mergeParameters(pathLevel: pathParameters, operationLevel: operation.array("parameters") ?? [])
        for rawParam in merged {
            let param = deref(rawParam)
            guard param.objectMembers != nil else {
                warn("参数定义不是对象，已跳过（\(label)）")
                continue
            }
            let paramName = param.string("name")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let location = param.string("in")?.lowercased() ?? ""
            if paramName.isEmpty || location.isEmpty {
                warn("参数缺少 name / in，已跳过（\(label)）")
                continue
            }
            switch location {
            case "path":
                break
            case "query":
                queryItems.append(KeyValueItem(key: paramName, value: explicitExampleString(from: param) ?? ""))
            case "header":
                let lowerName = paramName.lowercased()
                if ["authorization", "proxy-authorization", "cookie"].contains(lowerName) {
                    warn("已跳过认证相关请求头参数「\(paramName)」（\(label)）：请在 tRequest 里用凭证引用或环境变量配置")
                } else if !HTTPHeaderValidation.isValidName(paramName) {
                    warn("请求头参数名「\(paramName)」不合法，已跳过（\(label)）")
                } else {
                    headers.append(KeyValueItem(key: paramName, value: explicitExampleString(from: param) ?? ""))
                }
            case "cookie":
                warn("暂不支持 cookie 参数「\(paramName)」，已跳过（\(label)）")
            default:
                warn("未知的参数位置「\(location)」（参数「\(paramName)」），已跳过（\(label)）")
            }
        }

        // 请求体
        var body: RequestBody = .none
        if let requestBody = operation.member("requestBody") {
            body = parseRequestBody(requestBody, label: label) ?? .none
        }

        // 认证：只给提示，不写凭证
        let securityList: [OpenAPIValue]? = {
            if let operationSecurity = operation.array("security") { return operationSecurity }
            return root.array("security")
        }()
        if let securityList, let text = securityRequirementText(securityList) {
            warn("「\(name)」需要认证：\(text)；未自动写入凭证，请手动配置凭证引用或环境变量")
        }

        if operation.member("callbacks") != nil {
            warn("已跳过 callbacks（\(label)）：tRequest 不支持回调定义")
        }

        return APIRequest(
            name: name,
            method: method,
            url: url,
            queryItems: queryItems,
            headers: headers,
            body: body,
            auth: .none
        )
    }

    func mergeParameters(pathLevel: [OpenAPIValue], operationLevel: [OpenAPIValue]) -> [OpenAPIValue] {
        var result: [OpenAPIValue] = []
        var indexByKey: [String: Int] = [:]
        for raw in pathLevel + operationLevel {
            let param = deref(raw)
            let key = "\(param.string("in")?.lowercased() ?? "")\u{1F}\(param.string("name") ?? "")"
            if let existing = indexByKey[key] {
                result[existing] = param
            } else {
                indexByKey[key] = result.count
                result.append(param)
            }
        }
        return result
    }

    // MARK: 请求体

    func parseRequestBody(_ raw: OpenAPIValue, label: String) -> RequestBody? {
        let requestBody = deref(raw)
        guard let content = requestBody.object("content"), !content.isEmpty else {
            return nil
        }
        var picked = content[0]
        var bestScore = mediaScore(picked.key)
        for item in content.dropFirst() {
            let score = mediaScore(item.key)
            if score < bestScore {
                bestScore = score
                picked = item
            }
        }
        for item in content where item.key != picked.key {
            warn("请求体只导入「\(picked.key)」，已跳过其它 Content-Type「\(item.key)」（\(label)）")
        }
        let mediaType = picked.key.trimmingCharacters(in: .whitespaces)
        let media = deref(picked.value)
        let lower = mediaType.lowercased()

        if lower.contains("json") {
            return parseJSONBody(media: media, contentType: mediaType)
        }
        if lower.hasPrefix("application/x-www-form-urlencoded") {
            return parseFormBody(media: media)
        }
        if lower.hasPrefix("multipart/form-data") {
            return parseMultipartBody(media: media)
        }
        if lower.hasPrefix("application/octet-stream") {
            return .binary(base64: "")
        }
        // 其它类型 → raw 文本
        var text = ""
        if let example = explicitMediaExample(media) {
            text = example.exampleText ?? ""
        } else if let schema = media.member("schema").map({ deref($0) }) {
            var visiting = Set<String>()
            if let generated = example(for: schema, visiting: &visiting, depth: 0) {
                text = generated.exampleText ?? ""
            }
        }
        warn("请求体 Content-Type「\(mediaType)」按 raw 文本导入（\(label)）")
        return .raw(text: text, contentType: mediaType)
    }

    func mediaScore(_ contentType: String) -> Int {
        let lower = contentType.lowercased()
        if lower.contains("json") { return 0 }
        if lower.hasPrefix("application/x-www-form-urlencoded") { return 1 }
        if lower.hasPrefix("multipart/form-data") { return 2 }
        if lower.hasPrefix("application/octet-stream") { return 3 }
        return 4
    }

    func explicitMediaExample(_ media: OpenAPIValue) -> OpenAPIValue? {
        if let example = media.member("example") { return example }
        if let examples = media.member("examples") {
            if let members = examples.objectMembers, let first = members.first, let value = first.value.member("value") {
                return value
            }
            if let array = examples.arrayValue, let first = array.first {
                return first
            }
        }
        return nil
    }

    func parseJSONBody(media: OpenAPIValue, contentType: String) -> RequestBody {
        let schema = media.member("schema").map { deref($0) }
        var value: OpenAPIValue? = nil
        if let example = explicitMediaExample(media) {
            value = example
        } else if let schema {
            var visiting = Set<String>()
            value = example(for: schema, visiting: &visiting, depth: 0)
        }
        guard let value else {
            return .raw(text: "{}", contentType: contentType)
        }
        // JSON 但 schema 声明是字符串（例如导出器把非 JSON 文本按字符串存）：把字符串原样当请求文本
        if case .string(let text) = value, let schema, resolvedTypeName(of: schema) == "string" {
            return .raw(text: text, contentType: contentType)
        }
        return .raw(text: value.jsonString(pretty: true), contentType: contentType)
    }

    func parseFormBody(media: OpenAPIValue) -> RequestBody {
        var items: [KeyValueItem] = []
        if let schema = media.member("schema").map({ deref($0) }) {
            for prop in schemaProperties(schema) {
                items.append(KeyValueItem(key: prop.key, value: explicitExampleStringFromSchema(prop.value, visiting: &emptyVisiting, depth: 0) ?? ""))
            }
        } else if let example = explicitMediaExample(media), let members = example.objectMembers {
            for member in members {
                items.append(KeyValueItem(key: member.key, value: member.value.exampleText ?? ""))
            }
        }
        return .formUrlEncoded(items)
    }

    func parseMultipartBody(media: OpenAPIValue) -> RequestBody {
        var parts: [MultipartPart] = []
        guard let schema = media.member("schema").map({ deref($0) }) else { return .multipart(parts) }
        let encoding = media.object("encoding")
        for prop in schemaProperties(schema) {
            let propSchema = deref(prop.value)
            let type = resolvedTypeName(of: propSchema)?.lowercased() ?? ""
            let format = propSchema.string("format")?.lowercased() ?? ""
            let encodingContentType = encoding?.first(where: { $0.key == prop.key })?.value.string("contentType")?.lowercased() ?? ""
            let looksBinary = (type == "string" && format == "binary")
                || encodingContentType.hasPrefix("application/octet-stream")
                || encodingContentType.hasPrefix("image/")
                || encodingContentType.hasPrefix("application/pdf")
            if looksBinary {
                let rawContentType = encoding?.first(where: { $0.key == prop.key })?.value.string("contentType")
                let contentType = rawContentType?.split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) }
                parts.append(.file(name: prop.key, path: "", contentType: contentType))
            } else {
                parts.append(.text(name: prop.key, value: explicitExampleStringFromSchema(propSchema, visiting: &emptyVisiting, depth: 0) ?? ""))
            }
        }
        return .multipart(parts)
    }

    var emptyVisiting = Set<String>()

    /// schema 的 properties（展开 `$ref` 与 `allOf`；自己的 properties 覆盖 allOf 里的同名项）。
    func schemaProperties(_ schema: OpenAPIValue) -> [OpenAPIObjectMember] {
        var visiting = Set<String>()
        return schemaProperties(schema, visiting: &visiting, depth: 0)
    }

    func schemaProperties(_ schema: OpenAPIValue, visiting: inout Set<String>, depth: Int) -> [OpenAPIObjectMember] {
        if depth > maxSchemaDepth { return [] }
        var node = schema
        var insertedRef: String? = nil
        if let ref = schema.string("$ref") {
            if visiting.contains(ref) { return [] }
            guard ref.hasPrefix("#"), let target = resolvePointer(ref) else { return [] }
            visiting.insert(ref)
            insertedRef = ref
            node = target
        }
        defer { if let insertedRef { visiting.remove(insertedRef) } }
        var props: [OpenAPIObjectMember] = []
        if let allOf = node.array("allOf") {
            for branch in allOf {
                for prop in schemaProperties(branch, visiting: &visiting, depth: depth + 1) {
                    Self.setMember(&props, prop)
                }
            }
        }
        if let own = node.object("properties") {
            for prop in own { Self.setMember(&props, prop) }
        }
        return props
    }

    // MARK: 示例生成

    /// 示例值字符串（query / header / 表单字段）：只认显式 example → examples → schema.example / default / enum / const，否则 nil。
    func explicitExampleString(from owner: OpenAPIValue) -> String? {
        if let example = owner.member("example") { return example.exampleText }
        if let examples = owner.member("examples") {
            if let members = examples.objectMembers, let first = members.first, let value = first.value.member("value") {
                return value.exampleText
            }
            if let array = examples.arrayValue, let first = array.first {
                return first.exampleText
            }
        }
        if let schema = owner.member("schema") {
            var visiting = Set<String>()
            return explicitExampleStringFromSchema(schema, visiting: &visiting, depth: 0)
        }
        return nil
    }

    func explicitExampleStringFromSchema(_ schema: OpenAPIValue, visiting: inout Set<String>, depth: Int) -> String? {
        if depth > maxSchemaDepth { return nil }
        var node = schema
        var insertedRef: String? = nil
        if let ref = schema.string("$ref") {
            if visiting.contains(ref) { return nil }
            guard ref.hasPrefix("#"), let target = resolvePointer(ref) else { return nil }
            visiting.insert(ref)
            insertedRef = ref
            node = target
        }
        defer { if let insertedRef { visiting.remove(insertedRef) } }
        if let example = node.member("example") { return example.exampleText }
        if let examples = node.array("examples"), let first = examples.first { return first.exampleText }
        if let value = node.member("default") { return value.exampleText }
        if let value = node.member("const") { return value.exampleText }
        if let values = node.array("enum"), let first = values.first { return first.exampleText }
        if let oneOf = node.array("oneOf"), let first = oneOf.first {
            return explicitExampleStringFromSchema(first, visiting: &visiting, depth: depth + 1)
        }
        if let anyOf = node.array("anyOf"), let first = anyOf.first {
            return explicitExampleStringFromSchema(first, visiting: &visiting, depth: depth + 1)
        }
        if let allOf = node.array("allOf") {
            for branch in allOf {
                if let text = explicitExampleStringFromSchema(branch, visiting: &visiting, depth: depth + 1) { return text }
            }
        }
        return nil
    }

    /// 按 schema 生成示例值（显式 example / default / const / enum 优先；再按 type 生成最小骨架；`$ref` 带环检测与深度上限）。
    func example(for schema: OpenAPIValue, visiting: inout Set<String>, depth: Int) -> OpenAPIValue? {
        if depth > maxSchemaDepth {
            warn("schema 嵌套过深（超过 \(maxSchemaDepth) 层），示例已截断")
            return nil
        }
        var node = schema
        var insertedRef: String? = nil
        if let ref = schema.string("$ref") {
            if visiting.contains(ref) {
                warn("检测到循环引用「\(ref)」，示例已截断展开")
                return nil
            }
            guard ref.hasPrefix("#") else {
                warn("不支持外部引用「\(ref)」，已忽略")
                return nil
            }
            guard let target = resolvePointer(ref) else {
                warn("无法解析引用「\(ref)」，已忽略")
                return nil
            }
            visiting.insert(ref)
            insertedRef = ref
            node = target
        }
        defer { if let insertedRef { visiting.remove(insertedRef) } }
        if let example = node.member("example") { return example }
        if let examples = node.array("examples"), let first = examples.first { return first }
        if let value = node.member("default") { return value }
        if let value = node.member("const") { return value }
        if let values = node.array("enum"), let first = values.first { return first }

        if let allOf = node.array("allOf") {
            var merged: [OpenAPIObjectMember] = []
            var fallback: OpenAPIValue? = nil
            var producedObject = false
            for branch in allOf {
                guard let branchValue = example(for: branch, visiting: &visiting, depth: depth + 1) else { continue }
                if case .object(let members) = branchValue {
                    producedObject = true
                    for member in members { Self.setMember(&merged, member) }
                } else if fallback == nil {
                    fallback = branchValue
                }
            }
            if let props = node.object("properties") {
                producedObject = true
                for prop in props {
                    let value = example(for: prop.value, visiting: &visiting, depth: depth + 1) ?? .null
                    Self.setMember(&merged, OpenAPIObjectMember(key: prop.key, value: value))
                }
            }
            if producedObject { return .object(merged) }
            if let fallback { return fallback }
        }
        if let oneOf = node.array("oneOf"), let first = oneOf.first {
            return example(for: first, visiting: &visiting, depth: depth + 1)
        }
        if let anyOf = node.array("anyOf"), let first = anyOf.first {
            return example(for: first, visiting: &visiting, depth: depth + 1)
        }

        let typeName = resolvedTypeName(of: node)
        let hasProperties = node.member("properties") != nil
        if typeName == "object" || (typeName == nil && hasProperties) {
            var members: [OpenAPIObjectMember] = []
            if let props = node.object("properties") {
                for prop in props {
                    let value = example(for: prop.value, visiting: &visiting, depth: depth + 1) ?? .null
                    members.append(OpenAPIObjectMember(key: prop.key, value: value))
                }
            }
            return .object(members)
        }
        if typeName == "array" || (typeName == nil && node.member("items") != nil) {
            if let prefix = node.array("prefixItems") {
                let values = prefix.compactMap { example(for: $0, visiting: &visiting, depth: depth + 1) }
                return .array(values)
            }
            if let items = node.member("items"), let itemValue = example(for: items, visiting: &visiting, depth: depth + 1) {
                return .array([itemValue])
            }
            return .array([])
        }
        switch typeName {
        case "string": return .string("")
        case "integer", "number": return .number("0")
        case "boolean": return .bool(false)
        case "null": return .null
        default: return nil
        }
    }

    /// schema 的 type（兼容 3.1 的 `type: ["string", "null"]` —— 取第一个不是 null 的类型）。
    func resolvedTypeName(of node: OpenAPIValue) -> String? {
        if let type = node.string("type") { return type.lowercased() }
        if let array = node.array("type") {
            let names = array.compactMap { $0.stringValue?.lowercased() }
            return names.first(where: { $0 != "null" }) ?? names.first
        }
        return nil
    }

    // MARK: 认证

    func securityRequirementText(_ security: [OpenAPIValue]) -> String? {
        var parts: [String] = []
        for requirement in security {
            guard let members = requirement.objectMembers, !members.isEmpty else { continue }
            let names = members.map { describeSecurityScheme($0.key) }
            parts.append(names.joined(separator: " + "))
        }
        guard !parts.isEmpty else { return nil }
        var unique: [String] = []
        for part in parts where !unique.contains(part) { unique.append(part) }
        return unique.joined(separator: " 或 ")
    }

    func describeSecurityScheme(_ name: String) -> String {
        guard let rawDefinition = root.member("components")?.member("securitySchemes")?.member(name) else { return name }
        let definition = deref(rawDefinition)
        switch definition.string("type")?.lowercased() ?? "" {
        case "http":
            return "\(name)（HTTP \(definition.string("scheme") ?? "http")）"
        case "apikey":
            let location = definition.string("in") ?? "header"
            let keyName = definition.string("name") ?? name
            return "\(name)（API Key，\(location)：\(keyName)）"
        case "oauth2":
            return "\(name)（OAuth2）"
        case "openidconnect":
            return "\(name)（OpenID Connect）"
        case "mutualtls":
            return "\(name)（双向 TLS）"
        default:
            return name
        }
    }

    // MARK: $ref 解析

    /// 解析本地 JSON Pointer（`#/components/schemas/Pet`）。外部引用 / 找不到返回 nil。
    func resolvePointer(_ ref: String) -> OpenAPIValue? {
        let trimmed = ref.trimmingCharacters(in: .whitespaces)
        if trimmed == "#" { return root }
        guard trimmed.hasPrefix("#/") else { return nil }
        var current = root
        for rawPart in trimmed.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false) {
            var part = String(rawPart)
                .replacingOccurrences(of: "~1", with: "/")
                .replacingOccurrences(of: "~0", with: "~")
            if let decoded = part.removingPercentEncoding { part = decoded }
            if let members = current.objectMembers {
                guard let found = members.last(where: { $0.key == part }) else { return nil }
                current = found.value
            } else if let items = current.arrayValue, let index = Int(part), index >= 0, index < items.count {
                current = items[index]
            } else {
                return nil
            }
        }
        return current
    }

    /// 展开一层 `$ref` 链（带跳数上限与环检测；失败给 warning 并返回空对象）。
    func deref(_ value: OpenAPIValue) -> OpenAPIValue {
        var current = value
        var seen = Set<String>()
        var hops = 0
        while let ref = current.string("$ref"), hops < 32 {
            hops += 1
            if seen.contains(ref) {
                warn("检测到循环引用「\(ref)」，已停止展开")
                return .object([])
            }
            seen.insert(ref)
            guard ref.hasPrefix("#") else {
                warn("不支持外部引用「\(ref)」，已忽略")
                return .object([])
            }
            guard let target = resolvePointer(ref) else {
                warn("无法解析引用「\(ref)」，已忽略")
                return .object([])
            }
            current = target
        }
        return current
    }

    // MARK: 扩展字段汇总

    func collectExtensions(from value: OpenAPIValue, depth: Int = 0) {
        if depth > 64 { return }
        switch value {
        case .object(let members):
            for member in members {
                if member.key.lowercased().hasPrefix("x-") {
                    extensionCount += 1
                    if !extensionKeys.contains(member.key) { extensionKeys.append(member.key) }
                }
                collectExtensions(from: member.value, depth: depth + 1)
            }
        case .array(let items):
            for item in items { collectExtensions(from: item, depth: depth + 1) }
        default:
            break
        }
    }

    static func setMember(_ members: inout [OpenAPIObjectMember], _ member: OpenAPIObjectMember) {
        if let existing = members.lastIndex(where: { $0.key == member.key }) {
            members[existing].value = member.value
        } else {
            members.append(member)
        }
    }
}

// MARK: - Swagger 2.0 尽力而为转换

/// 把 Swagger 2.0 文档转成 OpenAPI 3 形状（host / basePath / schemes → servers，definitions → components.schemas，
/// body / formData 参数 → requestBody，securityDefinitions → components.securitySchemes）。
struct Swagger2Normalizer {

    let root: OpenAPIValue
    var warnings: [String] = []

    init(root: OpenAPIValue) {
        self.root = root
    }

    mutating func warn(_ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
    }

    func lookupOriginal(_ ref: String) -> OpenAPIValue? {
        guard ref.hasPrefix("#/") else { return nil }
        var current = root
        for rawPart in ref.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false) {
            let part = String(rawPart)
                .replacingOccurrences(of: "~1", with: "/")
                .replacingOccurrences(of: "~0", with: "~")
            if let members = current.objectMembers {
                guard let found = members.last(where: { $0.key == part }) else { return nil }
                current = found.value
            } else {
                return nil
            }
        }
        return current
    }

    /// 把 `$ref` 里的 `#/definitions/…`、`#/parameters/…`、`#/responses/…` 改写到 `#/components/…`。
    func rewriteRefs(_ value: OpenAPIValue, depth: Int = 0) -> OpenAPIValue {
        if depth > 64 { return value }
        switch value {
        case .object(let members):
            return .object(members.map { member in
                if member.key == "$ref", let ref = member.value.stringValue {
                    var newRef = ref
                    if newRef.hasPrefix("#/definitions/") {
                        newRef = "#/components/schemas/" + String(newRef.dropFirst("#/definitions/".count))
                    } else if newRef.hasPrefix("#/parameters/") {
                        newRef = "#/components/parameters/" + String(newRef.dropFirst("#/parameters/".count))
                    } else if newRef.hasPrefix("#/responses/") {
                        newRef = "#/components/responses/" + String(newRef.dropFirst("#/responses/".count))
                    }
                    return OpenAPIObjectMember(key: member.key, value: .string(newRef))
                }
                return OpenAPIObjectMember(key: member.key, value: rewriteRefs(member.value, depth: depth + 1))
            })
        case .array(let items):
            return .array(items.map { rewriteRefs($0, depth: depth + 1) })
        default:
            return value
        }
    }

    enum ParamKind {
        case normal
        case body
        case formData
    }

    mutating func normalize() -> OpenAPIValue {
        // servers
        var servers: [OpenAPIValue] = []
        let host = root.string("host")?.trimmingCharacters(in: .whitespaces) ?? ""
        let basePath = root.string("basePath")?.trimmingCharacters(in: .whitespaces) ?? ""
        let schemes = root.array("schemes")?.compactMap { $0.stringValue } ?? []
        if !host.isEmpty {
            let scheme = schemes.first ?? "https"
            if schemes.count > 1 {
                warn("Swagger 2.0 声明了多个 schemes（\(schemes.joined(separator: "、"))），只导入第一个「\(scheme)」")
            }
            servers.append(.object([OpenAPIObjectMember(key: "url", value: .string("\(scheme)://\(host)\(basePath)"))]))
        } else if !basePath.isEmpty {
            servers.append(.object([OpenAPIObjectMember(key: "url", value: .string(basePath))]))
        }

        // components
        var components: [OpenAPIObjectMember] = []
        if let definitions = root.object("definitions") {
            components.append(OpenAPIObjectMember(key: "schemas", value: rewriteRefs(.object(definitions))))
        }
        if let securityDefinitions = root.object("securityDefinitions") {
            var converted: [OpenAPIObjectMember] = []
            for definition in securityDefinitions {
                let type = definition.value.string("type")?.lowercased() ?? ""
                switch type {
                case "basic":
                    converted.append(OpenAPIObjectMember(key: definition.key, value: .object([
                        OpenAPIObjectMember(key: "type", value: .string("http")),
                        OpenAPIObjectMember(key: "scheme", value: .string("basic"))
                    ])))
                case "apikey":
                    var members: [OpenAPIObjectMember] = [OpenAPIObjectMember(key: "type", value: .string("apiKey"))]
                    if let name = definition.value.string("name") {
                        members.append(OpenAPIObjectMember(key: "name", value: .string(name)))
                    }
                    members.append(OpenAPIObjectMember(key: "in", value: .string(definition.value.string("in") ?? "header")))
                    converted.append(OpenAPIObjectMember(key: definition.key, value: .object(members)))
                case "oauth2":
                    converted.append(OpenAPIObjectMember(key: definition.key, value: .object([
                        OpenAPIObjectMember(key: "type", value: .string("oauth2")),
                        OpenAPIObjectMember(key: "flows", value: .object([]))
                    ])))
                default:
                    converted.append(definition)
                }
            }
            components.append(OpenAPIObjectMember(key: "securitySchemes", value: .object(converted)))
        }
        if let parameters = root.object("parameters") {
            components.append(OpenAPIObjectMember(key: "parameters", value: rewriteRefs(.object(parameters))))
        }
        if let responses = root.object("responses") {
            components.append(OpenAPIObjectMember(key: "responses", value: rewriteRefs(.object(responses))))
        }

        // paths
        let rootConsumes = root.array("consumes")?.compactMap { $0.stringValue } ?? []
        var newPaths: [OpenAPIObjectMember] = []
        if let paths = root.object("paths") {
            for pathMember in paths {
                guard pathMember.key.hasPrefix("/"), let pathItemMembers = pathMember.value.objectMembers else {
                    newPaths.append(pathMember)
                    continue
                }
                let pathItem = OpenAPIValue.object(pathItemMembers)
                let pathLevelParams = pathItem.array("parameters") ?? []
                var newItemMembers: [OpenAPIObjectMember] = []
                for member in pathItemMembers {
                    let lower = member.key.lowercased()
                    if ["get", "put", "post", "delete", "options", "head", "patch"].contains(lower), let operation = member.value.objectMembers.map({ OpenAPIValue.object($0) }) {
                        let consumes = operation.array("consumes")?.compactMap { $0.stringValue } ?? rootConsumes
                        newItemMembers.append(OpenAPIObjectMember(
                            key: member.key,
                            value: convertOperation(operation, pathLevelParams: pathLevelParams, consumes: consumes)
                        ))
                    } else if lower == "parameters" {
                        let converted = convertParams(pathLevelParams, consumes: rootConsumes)
                        let nonBody = converted.filter { $0.kind == .normal }.map(\.value)
                        newItemMembers.append(OpenAPIObjectMember(key: "parameters", value: .array(nonBody)))
                    } else if lower == "consumes" || lower == "produces" {
                        continue
                    } else {
                        newItemMembers.append(member)
                    }
                }
                newPaths.append(OpenAPIObjectMember(key: pathMember.key, value: .object(newItemMembers)))
            }
        }

        // 根对象
        var rootMembers: [OpenAPIObjectMember] = [
            OpenAPIObjectMember(key: "openapi", value: .string("3.0.3"))
        ]
        if let info = root.member("info") {
            rootMembers.append(OpenAPIObjectMember(key: "info", value: info))
        } else {
            rootMembers.append(OpenAPIObjectMember(key: "info", value: .object([
                OpenAPIObjectMember(key: "title", value: .string("Imported API")),
                OpenAPIObjectMember(key: "version", value: .string("1.0.0"))
            ])))
        }
        if !servers.isEmpty {
            rootMembers.append(OpenAPIObjectMember(key: "servers", value: .array(servers)))
        }
        if let tags = root.member("tags") {
            rootMembers.append(OpenAPIObjectMember(key: "tags", value: tags))
        }
        if let security = root.member("security") {
            rootMembers.append(OpenAPIObjectMember(key: "security", value: security))
        }
        rootMembers.append(OpenAPIObjectMember(key: "paths", value: .object(newPaths)))
        if !components.isEmpty {
            rootMembers.append(OpenAPIObjectMember(key: "components", value: .object(components)))
        }
        return .object(rootMembers)
    }

    /// 把 Swagger 2 参数转成 OpenAPI 3 参数对象（或 body / formData 的中间形态）。
    mutating func convertParams(_ params: [OpenAPIValue], consumes: [String]) -> [(kind: ParamKind, value: OpenAPIValue)] {
        var out: [(kind: ParamKind, value: OpenAPIValue)] = []
        for raw in params {
            if let converted = convertParam(raw) { out.append(converted) }
        }
        return out
    }

    /// 单个 Swagger 2 参数 → OpenAPI 3 形状。
    /// - `.normal` / `.formData`：返回转换后的参数对象（`type` / `format` / `items` / `enum` / `default` 等收进 `schema`）；
    /// - `.body`：返回 `{name, schema}`（由调用方组装 requestBody）。
    mutating func convertParam(_ raw: OpenAPIValue) -> (kind: ParamKind, value: OpenAPIValue)? {
        let resolved: OpenAPIValue
        if let ref = raw.string("$ref") {
            guard let target = lookupOriginal(ref) else {
                warn("Swagger 2.0 参数引用「\(ref)」无法解析，已跳过")
                return nil
            }
            resolved = target
        } else {
            resolved = raw
        }
        guard let members = resolved.objectMembers else { return nil }
        let location = resolved.string("in")?.lowercased() ?? ""
        let kind: ParamKind
        switch location {
        case "body": kind = .body
        case "formdata": kind = .formData
        default: kind = .normal
        }
        let name = resolved.string("name") ?? ""
        if kind == .body {
            let schema = resolved.member("schema") ?? .object([])
            return (.body, .object([
                OpenAPIObjectMember(key: "name", value: .string(name)),
                OpenAPIObjectMember(key: "schema", value: rewriteRefs(schema))
            ]))
        }
        let schemaKeys: Set<String> = [
            "type", "format", "items", "enum", "default", "pattern", "minimum", "maximum",
            "exclusiveminimum", "exclusivemaximum", "minlength", "maxlength", "minitems", "maxitems",
            "uniqueitems", "multipleof", "collectionformat"
        ]
        var schemaMembers: [OpenAPIObjectMember] = []
        var outMembers: [OpenAPIObjectMember] = []
        for member in members {
            let keyLower = member.key.lowercased()
            if keyLower == "collectionformat" || keyLower == "x-nullable" { continue }
            if schemaKeys.contains(keyLower) {
                if keyLower == "type", let type = member.value.stringValue, type.lowercased() == "file" {
                    schemaMembers.append(OpenAPIObjectMember(key: "type", value: .string("string")))
                    schemaMembers.append(OpenAPIObjectMember(key: "format", value: .string("binary")))
                } else if keyLower == "items" {
                    schemaMembers.append(OpenAPIObjectMember(key: "items", value: rewriteRefs(member.value)))
                } else {
                    schemaMembers.append(member)
                }
            } else {
                outMembers.append(member)
            }
        }
        if !schemaMembers.isEmpty {
            outMembers.append(OpenAPIObjectMember(key: "schema", value: .object(schemaMembers)))
        }
        return (kind, .object(outMembers))
    }

    mutating func convertOperation(_ operation: OpenAPIValue, pathLevelParams: [OpenAPIValue], consumes: [String]) -> OpenAPIValue {
        var outMembers: [OpenAPIObjectMember] = []
        var nonBody: [(key: String, value: OpenAPIValue)] = []
        var bodyParam: (name: String, schema: OpenAPIValue)? = nil
        var formParams: [OpenAPIValue] = []

        let allRaw = pathLevelParams + (operation.array("parameters") ?? [])
        for raw in allRaw {
            guard let converted = convertParam(raw) else { continue }
            switch converted.kind {
            case .body:
                bodyParam = (converted.value.string("name") ?? "body", converted.value.member("schema") ?? .object([]))
            case .formData:
                let name = converted.value.string("name") ?? ""
                if let existing = formParams.firstIndex(where: { $0.string("name") == name }) {
                    formParams[existing] = converted.value
                } else {
                    formParams.append(converted.value)
                }
            case .normal:
                let key = "\(converted.value.string("in")?.lowercased() ?? "")\u{1F}\(converted.value.string("name") ?? "")"
                if let existing = nonBody.firstIndex(where: { $0.key == key }) {
                    nonBody[existing].value = converted.value
                } else {
                    nonBody.append((key: key, value: converted.value))
                }
            }
        }

        for member in operation.objectMembers ?? [] {
            let lower = member.key.lowercased()
            switch lower {
            case "parameters", "consumes", "produces", "schemes":
                continue
            case "responses":
                outMembers.append(OpenAPIObjectMember(key: "responses", value: .object([
                    OpenAPIObjectMember(key: "200", value: .object([
                        OpenAPIObjectMember(key: "description", value: .string("OK"))
                    ]))
                ])))
            default:
                outMembers.append(member)
            }
        }
        if !nonBody.isEmpty {
            outMembers.append(OpenAPIObjectMember(key: "parameters", value: .array(nonBody.map(\.value))))
        }
        if let bodyParam {
            let contentType = pickMediaType(consumes)
            let media = OpenAPIValue.object([
                OpenAPIObjectMember(key: "schema", value: rewriteRefs(bodyParam.schema))
            ])
            outMembers.append(OpenAPIObjectMember(key: "requestBody", value: .object([
                OpenAPIObjectMember(key: "content", value: .object([
                    OpenAPIObjectMember(key: contentType, value: media)
                ]))
            ])))
        } else if !formParams.isEmpty {
            let hasBinary = formParams.contains { $0.member("schema")?.string("format")?.lowercased() == "binary" }
            let isMultipart = hasBinary || consumes.contains(where: { $0.lowercased().hasPrefix("multipart/form-data") })
            let contentType = isMultipart ? "multipart/form-data" : "application/x-www-form-urlencoded"
            var properties: [OpenAPIObjectMember] = []
            for param in formParams {
                let name = param.string("name") ?? ""
                if name.isEmpty { continue }
                var schema = param.member("schema") ?? .object([])
                if let example = param.member("example") {
                    schema = addOrReplace(schema, key: "example", value: example)
                }
                OpenAPIImportProcessor.setMember(&properties, OpenAPIObjectMember(key: name, value: schema))
            }
            let schema = OpenAPIValue.object([
                OpenAPIObjectMember(key: "type", value: .string("object")),
                OpenAPIObjectMember(key: "properties", value: .object(properties))
            ])
            let media = OpenAPIValue.object([
                OpenAPIObjectMember(key: "schema", value: schema)
            ])
            outMembers.append(OpenAPIObjectMember(key: "requestBody", value: .object([
                OpenAPIObjectMember(key: "content", value: .object([
                    OpenAPIObjectMember(key: contentType, value: media)
                ]))
            ])))
        }
        return .object(outMembers)
    }

    func pickMediaType(_ consumes: [String]) -> String {
        if let json = consumes.first(where: { $0.lowercased().contains("json") }) { return json }
        return consumes.first ?? "application/json"
    }

    func addOrReplace(_ value: OpenAPIValue, key: String, value newValue: OpenAPIValue) -> OpenAPIValue {
        guard case .object(let members) = value else { return value }
        var updated = members
        if let existing = updated.lastIndex(where: { $0.key == key }) {
            updated[existing].value = newValue
        } else {
            updated.append(OpenAPIObjectMember(key: key, value: newValue))
        }
        return .object(updated)
    }
}
