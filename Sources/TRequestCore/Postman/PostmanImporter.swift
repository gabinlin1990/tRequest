import Foundation
import CryptoKit

/// Postman Collection v2.1（JSON）导入成 tRequest 的集合 / 请求 / 环境。
///
/// 纯逻辑、不联网、不写文件、不读外部文件（multipart 文件字段只保留路径字符串）。
/// 容错原则：缺字段 / 未知字段 / 未知模式给默认值或跳过并记 warning，绝不因为一条坏条目整份失败；
/// 只有坏 JSON、顶层不是对象、明确是 v1 schema 才返回 errors。
public enum PostmanImporter {

    /// 文件夹嵌套上限：超过的子树跳过并 warning（防病态输入打爆递归栈）。
    public static let maxNestingDepth = 32
    /// warnings 条数上限（去重后）；超过后末尾补一条省略提示。
    public static let maxWarnings = 500

    // MARK: - 公开入口

    /// 解析 Postman Collection v2.1 JSON 文本。
    public static func parse(jsonData: String) -> PostmanImportResult {
        var collector = Collector()
        guard let data = jsonData.data(using: .utf8) else {
            collector.error("无法把输入转成 UTF-8 文本")
            return collector.build()
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            collector.error("不是合法的 JSON：\(shortError(error))")
            return collector.build()
        }
        guard let root = parsed as? [String: Any] else {
            collector.error("顶层不是 JSON 对象，不是 Postman Collection")
            return collector.build()
        }
        let info = root["info"] as? [String: Any]
        let rawItems = root["item"] as? [Any]
        guard info != nil || rawItems != nil else {
            collector.error("不是 Postman 集合：缺少 info 和 item")
            return collector.build()
        }

        // 集合名 + schema 校验
        var collectionName = "Postman Collection"
        if let info {
            if let declared = string(info["name"])?.trimmingCharacters(in: .whitespacesAndNewlines), !declared.isEmpty {
                collectionName = declared
            } else {
                collector.warn("集合缺少 info.name，使用默认名称「\(collectionName)」")
            }
            if let schema = string(info["schema"])?.trimmingCharacters(in: .whitespacesAndNewlines), !schema.isEmpty {
                let lower = schema.lowercased()
                if lower.contains("/v1") {
                    collector.error("只支持 Postman Collection v2.1（当前 schema：\(schema)）")
                    return collector.build()
                }
                if !lower.contains("/v2") {
                    collector.warn("未知的 schema「\(schema)」，按 Postman Collection v2.1 尝试解析")
                }
            }
        } else {
            collector.warn("集合缺少 info，按默认名称「\(collectionName)」导入")
        }

        // 集合级 auth / 脚本
        if let auth = root["auth"] as? [String: Any] {
            let type = authType(auth)
            if !type.isEmpty, type != "noauth" {
                collector.warn("集合级 auth（\(type)）不支持继承：请在各个请求里手动配置认证")
            }
        }
        if let events = root["event"] as? [Any], !events.isEmpty {
            collector.warn("集合级脚本（\(events.count) 条事件）未导入：tRequest 脚本在请求级，请改写后再启用")
        }

        // 集合级变量 → 环境
        let variables = importVariables(root["variable"], collectionName: collectionName, ctx: &collector)
        var environments: [APIEnvironment] = []
        if !variables.isEmpty {
            environments.append(APIEnvironment(
                id: stableUUID("postman:environment:\(collectionName)"),
                name: "\(collectionName) 变量",
                variables: variables
            ))
        }

        // 请求树
        var requests: [APIRequest] = []
        let items = rawItems ?? []
        if rawItems == nil {
            collector.warn("集合缺少 item 数组，按空集合导入")
        }
        let mappedItems = mapItems(
            items,
            path: [],
            collectionName: collectionName,
            depth: 0,
            ctx: &collector,
            flattened: &requests
        )
        let collection = CollectionGroup(
            id: stableUUID("postman:collection:\(collectionName)"),
            name: collectionName,
            items: mappedItems
        )

        collector.collections = [collection]
        collector.requests = requests
        collector.environments = environments
        collector.variables = variables
        return collector.build()
    }

    // MARK: - 稳定 UUID

    /// 由种子字符串派生确定性 UUID（SHA-256 前 16 字节，按 RFC 4122 设版本 / 变体位）。
    /// 同一份 Postman JSON 重复导入得到同一组 ID，便于幂等对比 / 去重。
    public static func stableUUID(_ seed: String) -> UUID {
        let digest = SHA256.hash(data: Data(seed.utf8))
        let bytes = Array(digest.prefix(16)).enumerated().map { index, byte -> UInt8 in
            var value = byte
            if index == 6 { value = (value & 0x0F) | 0x50 }
            if index == 8 { value = (value & 0x3F) | 0x80 }
            return value
        }
        let tuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: tuple)
    }

    // MARK: - item 树

    private static func mapItems(
        _ rawItems: [Any],
        path: [String],
        collectionName: String,
        depth: Int,
        ctx: inout Collector,
        flattened: inout [APIRequest]
    ) -> [CollectionItem] {
        var result: [CollectionItem] = []
        for (index, raw) in rawItems.enumerated() {
            guard let dict = raw as? [String: Any] else {
                ctx.warn("跳过无法识别的 item（不是对象）：\(pathLabel(path))")
                continue
            }
            let rawName = string(dict["name"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let seed = "\(collectionName)|\(path.joined(separator: "/"))|#\(index)|\(rawName)"

            if let requestValue = dict["request"] {
                let name = rawName.isEmpty ? "未命名请求" : rawName
                if rawName.isEmpty { ctx.warn("有一条请求缺少名称，已命名为「\(name)」") }
                let label = requestLabel(path, name)
                if let requestDict = requestValue as? [String: Any] {
                    var request = mapRequest(requestDict, name: name, path: path, seed: seed, label: label, ctx: &ctx)
                    applyEvents(dict["event"], to: &request, label: label, ctx: &ctx)
                    result.append(.request(request))
                    flattened.append(request)
                } else if let requestString = requestValue as? String {
                    var request = APIRequest(
                        id: stableUUID("postman:request:\(seed)"),
                        name: name,
                        method: .get,
                        url: requestString.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    ctx.warn("请求「\(label)」的 request 字段是字符串，已按 URL 导入（GET）")
                    applyEvents(dict["event"], to: &request, label: label, ctx: &ctx)
                    result.append(.request(request))
                    flattened.append(request)
                } else {
                    ctx.warn("请求「\(label)」的 request 字段格式不支持，已跳过")
                }
                continue
            }

            if let subItems = dict["item"] as? [Any] {
                let name = rawName.isEmpty ? "未命名分组" : rawName
                let label = requestLabel(path, name)
                if depth >= maxNestingDepth {
                    ctx.warn("文件夹嵌套超过 \(maxNestingDepth) 层，已跳过分组「\(label)」里的 \(subItems.count) 项")
                    continue
                }
                if let auth = dict["auth"] as? [String: Any] {
                    let type = authType(auth)
                    if !type.isEmpty, type != "noauth" {
                        ctx.warn("分组「\(label)」的 auth（\(type)）不支持继承：请在请求里手动配置")
                    }
                }
                if let events = dict["event"] as? [Any], !events.isEmpty {
                    ctx.warn("分组「\(label)」的 \(events.count) 条脚本事件未导入：tRequest 脚本在请求级")
                }
                let group = CollectionGroup(
                    id: stableUUID("postman:group:\(seed)"),
                    name: name,
                    items: mapItems(
                        subItems,
                        path: path + [name],
                        collectionName: collectionName,
                        depth: depth + 1,
                        ctx: &ctx,
                        flattened: &flattened
                    )
                )
                result.append(.group(group))
                continue
            }

            ctx.warn("跳过无法识别的 item（缺少 request / item）：「\(requestLabel(path, rawName.isEmpty ? "未命名项" : rawName))」")
        }
        return result
    }

    // MARK: - 单个请求

    private static func mapRequest(
        _ dict: [String: Any],
        name: String,
        path: [String],
        seed: String,
        label: String,
        ctx: inout Collector
    ) -> APIRequest {
        var request = APIRequest(id: stableUUID("postman:request:\(seed)"), name: name)

        // 方法
        if let rawMethod = string(dict["method"])?.trimmingCharacters(in: .whitespacesAndNewlines), !rawMethod.isEmpty {
            let upper = rawMethod.uppercased()
            if let method = HTTPMethod(rawValue: upper) {
                request.method = method
            } else {
                ctx.warn("请求「\(label)」使用了不支持的方法「\(rawMethod)」，已按 GET 导入")
                request.method = .get
            }
        }

        // URL + query
        let urlOutcome = parseURL(dict["url"], seed: "\(seed)|url")
        request.url = urlOutcome.url
        request.queryItems = urlOutcome.queryItems
        for warning in urlOutcome.warnings {
            ctx.warn("请求「\(label)」：\(warning)")
        }
        if request.url.isEmpty {
            ctx.warn("请求「\(label)」没有 URL")
        }

        // 请求头
        request.headers = parseHeaders(dict["header"], seed: "\(seed)|header", label: label, ctx: &ctx)
        let explicitContentType = request.headers.last {
            $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame
        }?.value

        // 请求体
        request.body = parseBody(
            dict["body"],
            seed: "\(seed)|body",
            explicitContentType: explicitContentType,
            label: label,
            ctx: &ctx
        )

        // 认证
        applyAuth(dict["auth"], request: &request, seed: "\(seed)|auth", label: label, ctx: &ctx)

        return request
    }

    // MARK: - URL

    private struct URLOutcome {
        var url: String = ""
        var queryItems: [KeyValueItem] = []
        var warnings: [String] = []
    }

    private static func parseURL(_ raw: Any?, seed: String) -> URLOutcome {
        if raw == nil { return URLOutcome() }
        if let text = raw as? String {
            return URLOutcome(url: text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let dict = raw as? [String: Any] else {
            return URLOutcome(warnings: ["url 字段格式不支持，已忽略"])
        }
        var outcome = URLOutcome()

        let rawString = string(dict["raw"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rawString.isEmpty {
            outcome.url = rawString
        } else {
            let proto = string(dict["protocol"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let host: String = {
                if let parts = dict["host"] as? [String] { return parts.joined(separator: ".") }
                return string(dict["host"]) ?? ""
            }()
            let path: String = {
                if let parts = dict["path"] as? [String] { return parts.joined(separator: "/") }
                return string(dict["path"]) ?? ""
            }()
            let port: String = {
                if let text = string(dict["port"]) { return text.trimmingCharacters(in: .whitespaces) }
                return ""
            }()
            var composed = ""
            if !proto.isEmpty { composed += "\(proto)://" }
            composed += host
            if !port.isEmpty { composed += ":\(port)" }
            if !path.isEmpty {
                let trimmedPath = path.hasPrefix("/") ? String(path.dropFirst()) : path
                composed += "/\(trimmedPath)"
            }
            outcome.url = composed
            if proto.isEmpty, !composed.isEmpty {
                outcome.warnings.append("url 对象缺少 protocol，已按原样拼接：\(composed)")
            }
        }

        // 从 raw 里拆掉 query（有 query 数组时以数组为权威）
        var rawQueryFromURL: String?
        if let mark = outcome.url.firstIndex(of: "?") {
            let queryPart = String(outcome.url[outcome.url.index(after: mark)...])
            rawQueryFromURL = queryPart
            if dict["query"] != nil {
                outcome.url = String(outcome.url[..<mark])
            }
        }

        if let queryArray = dict["query"] as? [Any] {
            var index = 0
            for entry in queryArray {
                guard let q = entry as? [String: Any] else { continue }
                if boolValue(q["disabled"]) == true { continue }
                let key = string(q["key"])?.trimmingCharacters(in: .whitespaces) ?? ""
                if key.isEmpty { continue }
                let value = string(q["value"]) ?? ""
                outcome.queryItems.append(KeyValueItem(
                    id: stableUUID("\(seed)|query#\(index)"),
                    key: key,
                    value: value,
                    enabled: true
                ))
                index += 1
            }
            // 数组里全是 disabled / 空，但 raw 里还带着 query：别丢，从 raw query 兜底解析
            if outcome.queryItems.isEmpty, let rawQueryFromURL, !rawQueryFromURL.isEmpty {
                outcome.queryItems = parseQueryString(rawQueryFromURL, seed: seed)
            }
        }

        // 路径变量（:id 之类）
        if let variables = dict["variable"] as? [Any], !variables.isEmpty {
            let names = variables.compactMap { entry -> String? in
                guard let d = entry as? [String: Any], let key = string(d["key"]), !key.isEmpty else { return nil }
                return ":" + key
            }
            let shown = names.isEmpty ? "" : "（\(names.joined(separator: "、"))）"
            outcome.warnings.append("URL 路径变量\(shown)不自动替换：请改用 {{变量}} 或手动替换")
        }
        return outcome
    }

    private static func parseQueryString(_ query: String, seed: String) -> [KeyValueItem] {
        var items: [KeyValueItem] = []
        var index = 0
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = decodeQueryComponent(String(parts.first ?? ""))
            if key.isEmpty { continue }
            let value = decodeQueryComponent(parts.count > 1 ? String(parts[1]) : "")
            items.append(KeyValueItem(
                id: stableUUID("\(seed)|query-raw#\(index)"),
                key: key,
                value: value,
                enabled: true
            ))
            index += 1
        }
        return items
    }

    private static func decodeQueryComponent(_ text: String) -> String {
        let plusDecoded = text.replacingOccurrences(of: "+", with: " ")
        return plusDecoded.removingPercentEncoding ?? plusDecoded
    }

    // MARK: - 请求头

    private static func parseHeaders(_ raw: Any?, seed: String, label: String, ctx: inout Collector) -> [KeyValueItem] {
        var items: [KeyValueItem] = []
        if let array = raw as? [Any] {
            var index = 0
            for entry in array {
                if let line = entry as? String {
                    if let parsed = parseHeaderLine(line) {
                        items.append(KeyValueItem(
                            id: stableUUID("\(seed)#\(index)"),
                            key: parsed.name,
                            value: parsed.value,
                            enabled: true
                        ))
                        index += 1
                    }
                    continue
                }
                guard let dict = entry as? [String: Any] else { continue }
                if boolValue(dict["disabled"]) == true { continue }
                guard let key = string(dict["key"])?.trimmingCharacters(in: .whitespaces), !key.isEmpty else { continue }
                let value = string(dict["value"]) ?? ""
                items.append(KeyValueItem(
                    id: stableUUID("\(seed)#\(index)"),
                    key: key,
                    value: value,
                    enabled: true
                ))
                index += 1
            }
            return items
        }
        if let text = raw as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ctx.warn("请求「\(label)」的 header 是字符串形式，已按「Name: value」逐行解析")
            var index = 0
            for line in text.split(whereSeparator: \.isNewline) {
                if let parsed = parseHeaderLine(String(line)) {
                    items.append(KeyValueItem(
                        id: stableUUID("\(seed)#\(index)"),
                        key: parsed.name,
                        value: parsed.value,
                        enabled: true
                    ))
                    index += 1
                }
            }
        }
        return items
    }

    private static func parseHeaderLine(_ line: String) -> (name: String, value: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("//") || trimmed.hasPrefix("#") { return nil }
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }
        let name = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
        let value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : (name, value)
    }

    // MARK: - 请求体

    private static func parseBody(
        _ raw: Any?,
        seed: String,
        explicitContentType: String?,
        label: String,
        ctx: inout Collector
    ) -> RequestBody {
        guard let dict = raw as? [String: Any] else { return .none }
        let mode = (string(dict["mode"]) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        switch mode {
        case "", "none":
            return .none

        case "raw":
            let text = string(dict["raw"]) ?? ""
            if text.isEmpty { return .none }
            let language = (((dict["options"] as? [String: Any])?["raw"] as? [String: Any])?["language"] as? String)?
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            let contentType = rawBodyContentType(language: language, text: text, explicit: explicitContentType)
            return .raw(text: text, contentType: contentType)

        case "urlencoded":
            guard let array = dict["urlencoded"] as? [Any] else { return .none }
            var items: [KeyValueItem] = []
            var index = 0
            for entry in array {
                guard let d = entry as? [String: Any] else { continue }
                if boolValue(d["disabled"]) == true { continue }
                guard let key = string(d["key"])?.trimmingCharacters(in: .whitespaces), !key.isEmpty else { continue }
                let value = string(d["value"]) ?? ""
                items.append(KeyValueItem(
                    id: stableUUID("\(seed)|field#\(index)"),
                    key: key,
                    value: value,
                    enabled: true
                ))
                index += 1
            }
            return items.isEmpty ? .none : .formUrlEncoded(items)

        case "formdata":
            guard let array = dict["formdata"] as? [Any] else { return .none }
            var parts: [MultipartPart] = []
            for entry in array {
                guard let d = entry as? [String: Any] else { continue }
                if boolValue(d["disabled"]) == true { continue }
                let key = string(d["key"])?.trimmingCharacters(in: .whitespaces) ?? ""
                if key.isEmpty {
                    ctx.warn("请求「\(label)」有一个表单字段缺少 key，已跳过")
                    continue
                }
                let fieldType = (string(d["type"]) ?? "text").trimmingCharacters(in: .whitespaces).lowercased()
                if fieldType == "file" {
                    let source = parseFileSource(d["src"])
                    for warning in source.warnings {
                        ctx.warn("请求「\(label)」的文件字段「\(key)」：\(warning)")
                    }
                    if source.path.isEmpty {
                        ctx.warn("请求「\(label)」的文件字段「\(key)」没有文件路径，已跳过")
                        continue
                    }
                    let contentType = string(d["contentType"])?.trimmingCharacters(in: .whitespaces)
                    parts.append(.file(
                        name: key,
                        path: source.path,
                        contentType: (contentType?.isEmpty ?? true) ? nil : contentType
                    ))
                } else {
                    parts.append(.text(name: key, value: string(d["value"]) ?? ""))
                }
            }
            return parts.isEmpty ? .none : .multipart(parts)

        case "graphql":
            ctx.warn("请求「\(label)」的请求体是 GraphQL：暂不支持导入，已按无请求体导入")
            return .none

        case "file":
            ctx.warn("请求「\(label)」的请求体是文件直传（file 模式）：暂不支持导入，已按无请求体导入")
            return .none

        default:
            ctx.warn("请求「\(label)」的请求体模式「\(mode)」不支持，已按无请求体导入")
            return .none
        }
    }

    private static func rawBodyContentType(language: String?, text: String, explicit: String?) -> String {
        if let explicit, !explicit.trimmingCharacters(in: .whitespaces).isEmpty {
            return explicit
        }
        switch language {
        case "json": return "application/json"
        case "xml": return "application/xml"
        case "html": return "text/html"
        case "javascript", "js": return "application/javascript"
        case "text", "plain": return "text/plain"
        default:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")), JSONTools.validateJSON(text).isValid {
                return "application/json"
            }
            return "text/plain"
        }
    }

    private static func parseFileSource(_ raw: Any?) -> (path: String, warnings: [String]) {
        if let text = raw as? String {
            return (text.trimmingCharacters(in: .whitespacesAndNewlines), [])
        }
        if let array = raw as? [String] {
            let nonEmpty = array.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if let first = nonEmpty.first {
                var warnings: [String] = []
                if nonEmpty.count > 1 {
                    warnings.append("多文件字段（\(nonEmpty.count) 个文件）只导入第一个")
                }
                return (first, warnings)
            }
        }
        return ("", [])
    }

    // MARK: - 认证

    private static func applyAuth(_ raw: Any?, request: inout APIRequest, seed: String, label: String, ctx: inout Collector) {
        guard let raw else { return }
        guard let dict = raw as? [String: Any] else {
            ctx.warn("请求「\(label)」的 auth 字段格式不支持，已跳过")
            return
        }
        let type = authType(dict)
        switch type {
        case "", "noauth":
            return

        case "bearer":
            let token = authParam(dict, type: "bearer", key: "token")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if token.isEmpty {
                ctx.warn("请求「\(label)」使用 bearer 认证但没有 token：请手动配置认证")
            } else if containsPlaceholder(token) {
                appendHeaderIfAbsent(name: "Authorization", value: "Bearer \(token)", to: &request, seed: "\(seed)|auto")
                ctx.warn("请求「\(label)」的 bearer token 是变量占位符，已保留为 Authorization 请求头")
            } else {
                ctx.warn("请求「\(label)」使用 bearer 认证（token 为明文）：未写入请求，请改用凭证仓库手动配置认证")
            }

        case "apikey":
            let keyName = authParam(dict, type: "apikey", key: "key")?.trimmingCharacters(in: .whitespaces) ?? ""
            let value = authParam(dict, type: "apikey", key: "value")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let location = (authParam(dict, type: "apikey", key: "in") ?? "header").trimmingCharacters(in: .whitespaces).lowercased()
            if keyName.isEmpty || value.isEmpty {
                ctx.warn("请求「\(label)」使用 apikey 认证但缺少 key / value：请手动配置认证")
            } else if !containsPlaceholder(value) {
                ctx.warn("请求「\(label)」的 apikey 认证值为明文：未写入请求，请改用凭证仓库手动配置认证")
            } else if location == "query" {
                request.queryItems.append(KeyValueItem(
                    id: stableUUID("\(seed)|apikey"),
                    key: keyName,
                    value: value,
                    enabled: true
                ))
                ctx.warn("请求「\(label)」的 apikey 是变量占位符，已保留为 query 参数「\(keyName)」")
            } else {
                appendHeaderIfAbsent(name: keyName, value: value, to: &request, seed: "\(seed)|auto")
                ctx.warn("请求「\(label)」的 apikey 是变量占位符，已保留为请求头「\(keyName)」")
            }

        case "basic":
            ctx.warn("请求「\(label)」使用 basic 认证：请在凭证仓库配置 Basic 凭证后引用（不写入明文）")

        default:
            ctx.warn("请求「\(label)」使用 \(type) 认证：暂不支持导入，请手动配置")
        }
    }

    private static func appendHeaderIfAbsent(name: String, value: String, to request: inout APIRequest, seed: String) {
        if request.headers.contains(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame }) { return }
        request.headers.append(KeyValueItem(
            id: stableUUID("\(seed)|\(name)"),
            key: name,
            value: value,
            enabled: true
        ))
    }

    private static func authType(_ dict: [String: Any]) -> String {
        (string(dict["type"]) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func authParam(_ dict: [String: Any], type: String, key: String) -> String? {
        guard let array = dict[type] as? [Any] else { return nil }
        for entry in array {
            guard let d = entry as? [String: Any] else { continue }
            let entryKey = string(d["key"])?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            if entryKey == key.lowercased() {
                return string(d["value"])
            }
        }
        return nil
    }

    private static func containsPlaceholder(_ text: String) -> Bool {
        text.contains("{{")
    }

    // MARK: - 脚本事件

    private static func applyEvents(_ raw: Any?, to request: inout APIRequest, label: String, ctx: inout Collector) {
        guard let events = raw as? [Any] else { return }
        var preScripts: [String] = []
        var postScripts: [String] = []
        for entry in events {
            guard let dict = entry as? [String: Any] else { continue }
            let listen = (string(dict["listen"]) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            var scriptText = ""
            var externalSource: String?
            if let scriptDict = dict["script"] as? [String: Any] {
                externalSource = string(scriptDict["src"])?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let lines = scriptDict["exec"] as? [String] {
                    scriptText = lines.joined(separator: "\n")
                } else if let text = scriptDict["exec"] as? String {
                    scriptText = text
                }
            } else if let text = dict["script"] as? String {
                scriptText = text
            } else {
                continue
            }
            if scriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let externalSource, !externalSource.isEmpty {
                    ctx.warn("请求「\(label)」的 \(listen.isEmpty ? "脚本" : listen) 引用外部脚本文件（\(externalSource)）：未导入")
                }
                continue
            }
            switch listen {
            case "prerequest":
                preScripts.append(scriptText)
            case "test":
                postScripts.append(scriptText)
            default:
                ctx.warn("请求「\(label)」有未知的脚本事件「\(listen.isEmpty ? "(空)" : listen)」：已跳过")
            }
        }
        if !preScripts.isEmpty {
            request.preRequestScript = commentedPostmanScript(preScripts.joined(separator: "\n\n"))
            ctx.warn("请求「\(label)」的 prerequest 脚本使用 Postman 的 pm.* API，与 tRequest 脚本环境不兼容：已注释保留在 preRequestScript 里，不会执行")
        }
        if !postScripts.isEmpty {
            request.postResponseScript = commentedPostmanScript(postScripts.joined(separator: "\n\n"))
            ctx.warn("请求「\(label)」的 test 脚本使用 Postman 的 pm.* API，与 tRequest 脚本环境不兼容：已注释保留在 postResponseScript 里，不会执行")
        }
    }

    /// 把 Postman 脚本原文整段注释成合法 JS（不会执行），保留原文便于手工改写。
    static func commentedPostmanScript(_ text: String) -> String {
        var lines: [String] = ["// 从 Postman 导入的脚本（已禁用）：使用 Postman 的 pm.* API，与 tRequest 脚本环境不兼容，仅注释保留原文"]
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let cleaned = String(line).replacingOccurrences(of: "\r", with: "")
            lines.append(cleaned.isEmpty ? "//" : "// \(cleaned)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 集合变量

    private static func importVariables(_ raw: Any?, collectionName: String, ctx: inout Collector) -> [KeyValueItem] {
        guard let array = raw as? [Any] else { return [] }
        var items: [KeyValueItem] = []
        for (index, entry) in array.enumerated() {
            guard let dict = entry as? [String: Any] else { continue }
            guard let key = string(dict["key"])?.trimmingCharacters(in: .whitespaces), !key.isEmpty else {
                ctx.warn("集合变量缺少 key，已跳过一项")
                continue
            }
            let type = (string(dict["type"]) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            let value = string(dict["value"]) ?? ""
            let enabled = !(boolValue(dict["disabled"]) == true)
            let id = stableUUID("postman:variable:\(collectionName)|\(index)|\(key)")
            if type == "secret" {
                // 项目里的环境文件会进 Git：secret 变量的值不落盘，只留空占位。
                ctx.warn("集合变量「\(key)」是 secret 类型：值不会写入项目文件，请改用凭证仓库并重新填写")
                items.append(KeyValueItem(id: id, key: key, value: "", enabled: enabled))
            } else {
                items.append(KeyValueItem(id: id, key: key, value: value, enabled: enabled))
            }
        }
        return items
    }

    // MARK: - 容错取值

    private static func string(_ any: Any?) -> String? {
        switch any {
        case let value as String: return value
        case let value as NSNumber: return value.stringValue
        case is NSNull, nil: return nil
        default: return nil
        }
    }

    private static func boolValue(_ any: Any?) -> Bool? {
        if let number = any as? NSNumber { return number.boolValue }
        if let flag = any as? Bool { return flag }
        return nil
    }

    private static func pathLabel(_ path: [String]) -> String {
        path.isEmpty ? "集合根" : path.joined(separator: "/")
    }

    private static func requestLabel(_ path: [String], _ name: String) -> String {
        (path + [name]).joined(separator: "/")
    }

    private static func shortError(_ error: Error) -> String {
        let text = error.localizedDescription
        return text.count > 160 ? String(text.prefix(160)) + "…" : text
    }

    // MARK: - 结果收集

    private struct Collector {
        var warnings: [String] = []
        var errors: [String] = []
        var collections: [CollectionGroup] = []
        var requests: [APIRequest] = []
        var environments: [APIEnvironment] = []
        var variables: [KeyValueItem] = []
        private var seenWarnings = Set<String>()
        private var droppedWarnings = 0

        mutating func warn(_ message: String) {
            guard seenWarnings.insert(message).inserted else { return }
            if warnings.count >= PostmanImporter.maxWarnings {
                droppedWarnings += 1
                return
            }
            warnings.append(message)
        }

        mutating func error(_ message: String) {
            errors.append(message)
        }

        mutating func build() -> PostmanImportResult {
            var finalWarnings = warnings
            if droppedWarnings > 0 {
                finalWarnings.append("还有 \(droppedWarnings) 条警告未列出（超过 \(PostmanImporter.maxWarnings) 条上限）")
            }
            return PostmanImportResult(
                collections: collections,
                requests: requests,
                environments: environments,
                variables: variables,
                warnings: finalWarnings,
                errors: errors
            )
        }
    }
}
