import Foundation

/// OpenAPI 导出结果：`json` 是 OpenAPI 3.0.3 子集文档（合法 JSON，可被 `OpenAPIImporter` 回读）；
/// `warnings` 是导出时丢信息的提示（敏感头被跳过、本地文件路径无法表达、URL 无法解析等）。
public struct OpenAPIExportResult: Sendable {
    public let json: String
    public let warnings: [String]
    /// 实际写进 `paths` 的 operation 数。
    public let operationCount: Int
    public let tagNames: [String]

    public init(json: String, warnings: [String], operationCount: Int, tagNames: [String]) {
        self.json = json
        self.warnings = warnings
        self.operationCount = operationCount
        self.tagNames = tagNames
    }
}

/// 把 tRequest 集合导出成 OpenAPI 3.0.3 子集（纯逻辑，不联网、不读写文件）。
///
/// 映射规则：
/// - **servers**：取导出请求里最常见的一个 origin（`scheme://host[:port]`）；其它 origin 的请求用 `operation.servers` 保留；
///   全部是相对路径时没有 `servers`；
/// - **paths**：从请求 URL 取路径，`{{var}}` → `{var}` 模板并生成 `in: path` 的必填参数；URL 自带的 query 与 `queryItems` 合成 `in: query` 参数；
/// - **headers**：非敏感请求头 → `in: header` 参数（`Content-Type` 由请求体表达、不单独导出）；
///   敏感头（`Authorization` / `Cookie` / `X-Api-Key` 等）**不导出**并给 warning；敏感 query / 表单值同样不写进导出（占位符 `{{…}}` 除外）；
/// - **requestBody**：raw → `content[contentType]`（JSON 会推导 schema + example；含 `{{变量}}` 的非法 JSON 按字符串 example 导出，可原样回读）；
///   form-urlencoded / multipart → `schema: {type: object, properties: …}`（multipart 文件字段导出为 `format: binary` 占位 + warning）；
///   binary → `application/octet-stream`（内容无法表达，非空时 warning）；
/// - **tags**：请求所属集合 / 最近一层分组名；每个 operation 的 `tags` 写这一个 tag；
/// - **responses**：没有示例时固定 `{"200": {"description": "OK"}}`；请求有保存的响应示例时，取**第一条**
///   2xx、正文完整（未截断）、类型是 JSON 或纯文本且非空的示例，写成
///   `responses[<状态码>] = { description: <示例名>, content: { <application/json | text/plain>: { schema, example } } }`
///   （JSON 示例解析后连同推导出的 schema 一起写；解析失败按字符串写）。不满足条件的示例（非 2xx / 被截断 /
///   二进制图片 / 空正文 / 第二条起）跳过，不写进导出也不告警；导入器不读响应示例（只做导出展示）。
public enum OpenAPIExporter {

    public static let defaultTitle = "tRequest Export"
    public static let defaultVersion = "1.0.0"
    public static let openAPIVersion = "3.0.3"

    /// 导出多个集合为一个 OpenAPI 文档。
    public static func export(
        collections: [CollectionGroup],
        title: String = OpenAPIExporter.defaultTitle,
        version: String = OpenAPIExporter.defaultVersion
    ) -> OpenAPIExportResult {
        let builder = OpenAPIExportBuilder()
        return builder.build(collections: collections, title: title, version: version)
    }

    /// 只导出一个集合（单集合时标题默认用集合名）。
    public static func export(
        collection: CollectionGroup,
        title: String? = nil,
        version: String = OpenAPIExporter.defaultVersion
    ) -> OpenAPIExportResult {
        let resolvedTitle = title ?? (collection.name.isEmpty ? defaultTitle : collection.name)
        return export(collections: [collection], title: resolvedTitle, version: version)
    }

    /// 直接拿到 JSON 文本（不关心 warning 时用）。
    public static func exportJSON(
        collections: [CollectionGroup],
        title: String = OpenAPIExporter.defaultTitle,
        version: String = OpenAPIExporter.defaultVersion
    ) -> String {
        export(collections: collections, title: title, version: version).json
    }
}

// MARK: - 构建器

final class OpenAPIExportBuilder {

    private struct Entry {
        let request: APIRequest
        let tag: String
    }

    private struct Prepared {
        let entry: Entry
        let origin: String?
        let path: String
        let pathParams: [String]
        let urlQuery: [(key: String, value: String)]
    }

    private var warnings: [String] = []
    private var pathOrder: [String] = []
    private var pathOps: [String: [(method: String, operation: OpenAPIValue)]] = [:]
    private var tagOrder: [String] = []
    private var operationCount = 0

    func build(collections: [CollectionGroup], title: String, version: String) -> OpenAPIExportResult {
        let entries = collect(collections)

        // 1) 解析每个请求的 URL → 路径 / query / origin
        var prepared: [Prepared] = []
        for entry in entries {
            let rawURL = entry.request.url.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = entry.request.name
            if rawURL.isEmpty {
                warning("请求「\(name)」没有 URL，已跳过")
                continue
            }
            guard let split = splitURL(rawURL) else {
                warning("请求「\(name)」的 URL「\(rawURL)」不是 http(s) 绝对地址或以 / 开头的路径，无法导出为 OpenAPI 路径，已跳过")
                continue
            }
            var (path, params) = convertPath(split.path)
            if !path.hasPrefix("/") { path = "/" + path }
            let urlQuery = split.query.map { queryItems(from: $0) } ?? []
            prepared.append(Prepared(entry: entry, origin: split.origin, path: path, pathParams: params, urlQuery: urlQuery))
        }

        // 2) servers：出现次数最多的 origin（并列取先出现的）
        var originCounts: [String: Int] = [:]
        var originOrder: [String] = []
        for item in prepared {
            guard let origin = item.origin else { continue }
            if originCounts[origin] == nil { originOrder.append(origin) }
            originCounts[origin, default: 0] += 1
        }
        var serverOrigin: String? = nil
        var bestCount = 0
        for origin in originOrder {
            let count = originCounts[origin] ?? 0
            if count > bestCount {
                bestCount = count
                serverOrigin = origin
            }
        }

        // 3) 每个请求 → operation
        for item in prepared {
            let request = item.entry.request
            let method = request.method.rawValue.lowercased()
            let tag = item.entry.tag
            var members: [OpenAPIObjectMember] = []
            members.append(OpenAPIObjectMember(key: "tags", value: .array([.string(tag)])))
            let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                members.append(OpenAPIObjectMember(key: "summary", value: .string(name)))
            }
            if let origin = item.origin, let serverOrigin, origin != serverOrigin {
                members.append(OpenAPIObjectMember(key: "servers", value: .array([
                    .object([OpenAPIObjectMember(key: "url", value: .string(origin))])
                ])))
                warning("请求「\(request.name)」指向的主机「\(origin)」与默认 servers「\(serverOrigin)」不同，已通过 operation.servers 保留")
            }

            // 参数：path → query → header
            var parameters: [OpenAPIValue] = []
            for paramName in item.pathParams {
                parameters.append(.object([
                    OpenAPIObjectMember(key: "name", value: .string(paramName)),
                    OpenAPIObjectMember(key: "in", value: .string("path")),
                    OpenAPIObjectMember(key: "required", value: .bool(true)),
                    OpenAPIObjectMember(key: "schema", value: .object([
                        OpenAPIObjectMember(key: "type", value: .string("string"))
                    ]))
                ]))
            }

            func appendValueParameter(name paramName: String, location: String, value: String, warnMessage: String) {
                var paramMembers: [OpenAPIObjectMember] = [
                    OpenAPIObjectMember(key: "name", value: .string(paramName)),
                    OpenAPIObjectMember(key: "in", value: .string(location)),
                    OpenAPIObjectMember(key: "schema", value: .object([
                        OpenAPIObjectMember(key: "type", value: .string("string"))
                    ]))
                ]
                var writtenValue = value
                let sensitive = HistoryRedaction.isSensitiveName(paramName) && !value.isEmpty && !Self.isPlaceholder(value)
                if sensitive {
                    writtenValue = ""
                    warning(warnMessage)
                }
                if !writtenValue.isEmpty {
                    paramMembers.append(OpenAPIObjectMember(key: "example", value: .string(writtenValue)))
                }
                parameters.append(.object(paramMembers))
            }

            for item in request.queryItems where item.isUsable {
                appendValueParameter(
                    name: item.key,
                    location: "query",
                    value: item.value,
                    warnMessage: "查询参数「\(item.key)」的值疑似敏感，已不写入导出示例值（请求「\(request.name)」）"
                )
            }
            for pair in item.urlQuery {
                let key = pair.key.trimmingCharacters(in: .whitespaces)
                if key.isEmpty { continue }
                appendValueParameter(
                    name: key,
                    location: "query",
                    value: pair.value,
                    warnMessage: "查询参数「\(key)」的值疑似敏感，已不写入导出示例值（请求「\(request.name)」）"
                )
            }
            for header in request.headers where header.isUsable {
                let lowerName = header.key.lowercased()
                if lowerName == "content-type" { continue }
                if HistoryRedaction.isSensitiveName(header.key) {
                    warning("已跳过敏感请求头「\(header.key)」（不会把凭证写入 OpenAPI 导出；请求「\(request.name)」）")
                    continue
                }
                guard HTTPHeaderValidation.isValidName(header.key) else {
                    warning("请求头名「\(header.key)」不合法，已跳过导出（请求「\(request.name)」）")
                    continue
                }
                appendValueParameter(
                    name: header.key,
                    location: "header",
                    value: header.value,
                    warnMessage: "请求头「\(header.key)」的值疑似敏感，已不写入导出示例值（请求「\(request.name)」）"
                )
            }
            if !parameters.isEmpty {
                members.append(OpenAPIObjectMember(key: "parameters", value: .array(parameters)))
            }

            if let requestBody = requestBodyValue(request.body, requestName: request.name) {
                members.append(OpenAPIObjectMember(key: "requestBody", value: requestBody))
            }
            members.append(OpenAPIObjectMember(key: "responses", value: responsesValue(for: request)))

            let operation = OpenAPIValue.object(members)
            addOperation(path: item.path, method: method, operation: operation, tag: tag, requestName: request.name)
        }

        // 4) 文档
        var documentMembers: [OpenAPIObjectMember] = [
            OpenAPIObjectMember(key: "openapi", value: .string(OpenAPIExporter.openAPIVersion)),
            OpenAPIObjectMember(key: "info", value: .object([
                OpenAPIObjectMember(key: "title", value: .string(title.isEmpty ? OpenAPIExporter.defaultTitle : title)),
                OpenAPIObjectMember(key: "version", value: .string(version.isEmpty ? OpenAPIExporter.defaultVersion : version))
            ]))
        ]
        if let serverOrigin {
            documentMembers.append(OpenAPIObjectMember(key: "servers", value: .array([
                .object([OpenAPIObjectMember(key: "url", value: .string(serverOrigin))])
            ])))
        }
        if !tagOrder.isEmpty {
            documentMembers.append(OpenAPIObjectMember(key: "tags", value: .array(tagOrder.map { tag in
                .object([OpenAPIObjectMember(key: "name", value: .string(tag))])
            })))
        }
        documentMembers.append(OpenAPIObjectMember(key: "paths", value: .object(pathOrder.map { path in
            let ops = pathOps[path] ?? []
            return OpenAPIObjectMember(key: path, value: .object(ops.map { op in
                OpenAPIObjectMember(key: op.method, value: op.operation)
            }))
        })))
        let json = OpenAPIValue.object(documentMembers).jsonString(pretty: true) + "\n"
        return OpenAPIExportResult(json: json, warnings: warnings, operationCount: operationCount, tagNames: tagOrder)
    }

    // MARK: 收集请求

    private func collect(_ collections: [CollectionGroup]) -> [Entry] {
        var out: [Entry] = []
        for collection in collections {
            let name = collection.name.trimmingCharacters(in: .whitespacesAndNewlines)
            collect(items: collection.items, tag: name.isEmpty ? "未分类" : name, into: &out)
        }
        return out
    }

    private func collect(items: [CollectionItem], tag: String, into out: inout [Entry]) {
        for item in items {
            switch item {
            case .request(let request):
                out.append(Entry(request: request, tag: tag))
            case .group(let group):
                let name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
                collect(items: group.items, tag: name.isEmpty ? tag : name, into: &out)
            }
        }
    }

    // MARK: 路径合并

    private func addOperation(path: String, method: String, operation: OpenAPIValue, tag: String, requestName: String) {
        if pathOps[path] == nil {
            pathOps[path] = []
            pathOrder.append(path)
        }
        if pathOps[path]!.contains(where: { $0.method == method }) {
            warning("路径「\(path)」的 \(method.uppercased()) 已存在，请求「\(requestName)」已跳过（OpenAPI 不允许同一路径 + 方法重复）")
            return
        }
        pathOps[path]!.append((method: method, operation: operation))
        operationCount += 1
        if !tagOrder.contains(tag) { tagOrder.append(tag) }
    }

    private func warning(_ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
    }

    // MARK: URL 拆解

    private struct SplitURL {
        let origin: String?
        let path: String
        let query: String?
    }

    /// 拆 http(s) URL / 以 `/` 开头的相对路径。`{{var}}` 不转义（不能用 `URLComponents`，它会把花括号编码 / 拒收）。
    private func splitURL(_ raw: String) -> SplitURL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let range = trimmed.range(of: "://") {
            let scheme = String(trimmed[..<range.lowerBound]).lowercased()
            guard scheme == "http" || scheme == "https" else { return nil }
            var rest = String(trimmed[range.upperBound...])
            let endOfAuthority = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
            let authority = String(rest[..<endOfAuthority])
            guard !authority.isEmpty else { return nil }
            rest = String(rest[endOfAuthority...])
            let (path, query) = splitPathQuery(rest)
            return SplitURL(origin: "\(scheme)://\(authority)", path: path, query: query)
        }
        if trimmed.hasPrefix("/") {
            let (path, query) = splitPathQuery(trimmed)
            return SplitURL(origin: nil, path: path, query: query)
        }
        return nil
    }

    private func splitPathQuery(_ input: String) -> (path: String, query: String?) {
        var body = input
        if let hash = body.firstIndex(of: "#") { body = String(body[..<hash]) }
        var query: String? = nil
        if let mark = body.firstIndex(of: "?") {
            query = String(body[body.index(after: mark)...])
            body = String(body[..<mark])
        }
        if body.isEmpty { body = "/" }
        return (body, query)
    }

    private func queryItems(from queryString: String) -> [(key: String, value: String)] {
        var out: [(key: String, value: String)] = []
        for pair in queryString.split(separator: "&", omittingEmptySubsequences: true) {
            let text = String(pair)
            if let equals = text.firstIndex(of: "=") {
                let rawName = String(text[..<equals])
                let rawValue = String(text[text.index(after: equals)...])
                out.append((Self.decodeQueryComponent(rawName), Self.decodeQueryComponent(rawValue)))
            } else {
                out.append((Self.decodeQueryComponent(text), ""))
            }
        }
        return out
    }

    private static func decodeQueryComponent(_ text: String) -> String {
        let plus = text.replacingOccurrences(of: "+", with: " ")
        return plus.removingPercentEncoding ?? plus
    }

    /// `{{var}}` → `{var}` 并收集路径参数名（按出现顺序去重）；非法占位符原样保留。
    private func convertPath(_ path: String) -> (path: String, params: [String]) {
        let chars = Array(path)
        var result = ""
        var params: [String] = []
        var i = 0
        while i < chars.count {
            if chars[i] == "{", i + 1 < chars.count, chars[i + 1] == "{" {
                var j = i + 2
                var name = ""
                var valid = true
                while j < chars.count {
                    if chars[j] == "}" {
                        if j + 1 < chars.count, chars[j + 1] == "}" { break }
                        valid = false
                        break
                    }
                    if chars[j] == "{" { valid = false; break }
                    name.append(chars[j])
                    j += 1
                }
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                if valid, j + 1 < chars.count, chars[j] == "}", chars[j + 1] == "}",
                   !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("{"), !trimmed.contains("}") {
                    result += "{" + trimmed + "}"
                    if !params.contains(trimmed) { params.append(trimmed) }
                    i = j + 2
                    continue
                }
                result.append(chars[i])
                i += 1
                continue
            }
            result.append(chars[i])
            i += 1
        }
        return (result, params)
    }

    private static func isPlaceholder(_ value: String) -> Bool {
        value.contains("{{") && value.contains("}}")
    }

    // MARK: 请求体

    private func mediaObject(schema: OpenAPIValue, example: OpenAPIValue?) -> OpenAPIValue {
        var members: [OpenAPIObjectMember] = [OpenAPIObjectMember(key: "schema", value: schema)]
        if let example {
            members.append(OpenAPIObjectMember(key: "example", value: example))
        }
        return .object(members)
    }

    private func contentObject(media: OpenAPIValue, contentType: String) -> OpenAPIValue {
        .object([OpenAPIObjectMember(key: "content", value: .object([
            OpenAPIObjectMember(key: contentType, value: media)
        ]))])
    }

    private func stringSchema() -> OpenAPIValue {
        .object([OpenAPIObjectMember(key: "type", value: .string("string"))])
    }

    /// operation 的 `responses`：没有可导出的响应示例时是 `{"200": {"description": "OK"}}`；
    /// 有则取**第一条** 2xx、正文完整（未截断）、类型为 JSON / 纯文本且非空的示例（规则见类型注释）。
    private func responsesValue(for request: APIRequest) -> OpenAPIValue {
        let fallback = OpenAPIValue.object([
            OpenAPIObjectMember(key: "200", value: .object([
                OpenAPIObjectMember(key: "description", value: .string("OK"))
            ]))
        ])
        let exportable = request.examples.first { example in
            guard (200..<300).contains(example.statusCode), !example.bodyTruncated else { return false }
            guard example.bodyKind == .json || example.bodyKind == .text else { return false }
            return !example.bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard let example = exportable else { return fallback }
        let trimmedName = example.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = trimmedName.isEmpty ? "OK" : trimmedName
        let media: OpenAPIValue
        let contentTypeKey: String
        if example.bodyKind == .json {
            contentTypeKey = "application/json"
            if let parsed = OpenAPIJSON.parse(example.bodyText).value {
                media = mediaObject(schema: inferredSchema(from: parsed, depth: 0), example: parsed)
            } else {
                // 声明是 JSON 但内容不合法：按字符串 example 导出（与请求体同一处理），不丢正文。
                media = mediaObject(schema: stringSchema(), example: .string(example.bodyText))
            }
        } else {
            contentTypeKey = "text/plain"
            media = mediaObject(schema: stringSchema(), example: .string(example.bodyText))
        }
        let response = OpenAPIValue.object([
            OpenAPIObjectMember(key: "description", value: .string(description)),
            OpenAPIObjectMember(key: "content", value: .object([
                OpenAPIObjectMember(key: contentTypeKey, value: media)
            ]))
        ])
        return .object([OpenAPIObjectMember(key: String(example.statusCode), value: response)])
    }

    private func requestBodyValue(_ body: RequestBody, requestName: String) -> OpenAPIValue? {
        switch body {
        case .none:
            return nil
        case .raw(let text, let contentType):
            let trimmedType = contentType.trimmingCharacters(in: .whitespaces)
            let finalType = trimmedType.isEmpty ? "text/plain" : trimmedType
            if JSONTools.isJSONContentType(finalType) {
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return contentObject(media: mediaObject(schema: stringSchema(), example: nil), contentType: finalType)
                }
                if let parsed = OpenAPIJSON.parse(text).value {
                    let schema = inferredSchema(from: parsed, depth: 0)
                    return contentObject(
                        media: mediaObject(schema: schema, example: parsed),
                        contentType: finalType
                    )
                }
                // 不是合法 JSON（例如含未加引号的 {{变量}}）：按字符串 example 导出，导入时可原样还原文本
                if !text.contains("{{") {
                    warning("请求「\(requestName)」的 JSON 请求体不是合法 JSON，已按字符串导出")
                }
                return contentObject(
                    media: mediaObject(schema: stringSchema(), example: .string(text)),
                    contentType: finalType
                )
            }
            return contentObject(
                media: mediaObject(schema: stringSchema(), example: text.isEmpty ? nil : .string(text)),
                contentType: finalType
            )
        case .formUrlEncoded(let items):
            var properties: [OpenAPIObjectMember] = []
            for item in items where item.isUsable {
                if properties.contains(where: { $0.key == item.key }) {
                    warning("请求「\(requestName)」的表单字段「\(item.key)」重复，已只导出第一个")
                    continue
                }
                var members: [OpenAPIObjectMember] = [OpenAPIObjectMember(key: "type", value: .string("string"))]
                let sensitive = HistoryRedaction.isSensitiveName(item.key) && !item.value.isEmpty && !Self.isPlaceholder(item.value)
                if sensitive {
                    warning("表单字段「\(item.key)」的值疑似敏感，已不写入导出示例值（请求「\(requestName)」）")
                } else if !item.value.isEmpty {
                    members.append(OpenAPIObjectMember(key: "example", value: .string(item.value)))
                }
                properties.append(OpenAPIObjectMember(key: item.key, value: .object(members)))
            }
            let schema = OpenAPIValue.object([
                OpenAPIObjectMember(key: "type", value: .string("object")),
                OpenAPIObjectMember(key: "properties", value: .object(properties))
            ])
            return contentObject(
                media: mediaObject(schema: schema, example: nil),
                contentType: "application/x-www-form-urlencoded"
            )
        case .multipart(let parts):
            var properties: [OpenAPIObjectMember] = []
            for part in parts {
                let fieldName = part.name
                if fieldName.isEmpty { continue }
                switch part {
                case .text(_, let value):
                    var members: [OpenAPIObjectMember] = [OpenAPIObjectMember(key: "type", value: .string("string"))]
                    if !value.isEmpty {
                        members.append(OpenAPIObjectMember(key: "example", value: .string(value)))
                    }
                    properties.append(OpenAPIObjectMember(key: fieldName, value: .object(members)))
                case .file(_, _, _):
                    warning("请求「\(requestName)」的 multipart 文件字段「\(fieldName)」的本地路径无法写入 OpenAPI，已导出为二进制字段占位")
                    properties.append(OpenAPIObjectMember(key: fieldName, value: .object([
                        OpenAPIObjectMember(key: "type", value: .string("string")),
                        OpenAPIObjectMember(key: "format", value: .string("binary"))
                    ])))
                }
            }
            let schema = OpenAPIValue.object([
                OpenAPIObjectMember(key: "type", value: .string("object")),
                OpenAPIObjectMember(key: "properties", value: .object(properties))
            ])
            return contentObject(
                media: mediaObject(schema: schema, example: nil),
                contentType: "multipart/form-data"
            )
        case .binary(let base64):
            if !base64.isEmpty {
                warning("请求「\(requestName)」的二进制请求体内容无法写入 OpenAPI，已只保留类型占位")
            }
            let schema = OpenAPIValue.object([
                OpenAPIObjectMember(key: "type", value: .string("string")),
                OpenAPIObjectMember(key: "format", value: .string("binary"))
            ])
            return contentObject(media: mediaObject(schema: schema, example: nil), contentType: "application/octet-stream")
        case .binaryFile(let path, let byteCount, _):
            if byteCount > 0 {
                warning("请求「\(requestName)」的二进制请求体是项目文件引用（.trequest/\(path)，\(byteCount) 字节），内容无法写入 OpenAPI，已只保留类型占位")
            }
            let schema = OpenAPIValue.object([
                OpenAPIObjectMember(key: "type", value: .string("string")),
                OpenAPIObjectMember(key: "format", value: .string("binary"))
            ])
            return contentObject(media: mediaObject(schema: schema, example: nil), contentType: "application/octet-stream")
        }
    }

    /// 从示例值反推一个最小 schema（对象 → properties，数组 → items 取第一个元素，数字区分 integer / number）。
    private func inferredSchema(from value: OpenAPIValue, depth: Int) -> OpenAPIValue {
        if depth > 32 { return .object([]) }
        switch value {
        case .null:
            return .object([])
        case .bool:
            return .object([OpenAPIObjectMember(key: "type", value: .string("boolean"))])
        case .number(let literal):
            let isInteger = !literal.contains(".") && !literal.lowercased().contains("e") && Int64(literal) != nil
            return .object([OpenAPIObjectMember(key: "type", value: .string(isInteger ? "integer" : "number"))])
        case .string:
            return .object([OpenAPIObjectMember(key: "type", value: .string("string"))])
        case .array(let items):
            if let first = items.first {
                return .object([
                    OpenAPIObjectMember(key: "type", value: .string("array")),
                    OpenAPIObjectMember(key: "items", value: inferredSchema(from: first, depth: depth + 1))
                ])
            }
            return .object([OpenAPIObjectMember(key: "type", value: .string("array"))])
        case .object(let members):
            var properties: [OpenAPIObjectMember] = []
            for member in members where !properties.contains(where: { $0.key == member.key }) {
                properties.append(OpenAPIObjectMember(key: member.key, value: inferredSchema(from: member.value, depth: depth + 1)))
            }
            return .object([
                OpenAPIObjectMember(key: "type", value: .string("object")),
                OpenAPIObjectMember(key: "properties", value: .object(properties))
            ])
        }
    }
}
