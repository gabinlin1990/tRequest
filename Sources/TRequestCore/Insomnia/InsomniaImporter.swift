import Foundation

/// Insomnia 导出文件（Kong / Insomnia 的 JSON 导出）→ tRequest 的集合 / 请求 / 环境。
///
/// 输入形状（v3 / v4 / v5 的常见结构都认）：
/// ```json
/// { "_type": "export", "__export_format": 4, "resources": [
///     {"_id": "wrk_1", "_type": "workspace", "name": "My API", "parentId": null},
///     {"_id": "fld_1", "_type": "request_group", "parentId": "wrk_1", "name": "Users"},
///     {"_id": "req_1", "_type": "request", "parentId": "fld_1", "name": "List",
///      "method": "GET", "url": "{{ _.baseUrl }}/users",
///      "parameters": [...], "headers": [...],
///      "body": {"mimeType": "application/json", "text": "..."},
///      "authentication": {"type": "bearer", "token": "..."},
///      "preRequestScript": "...", "afterResponseScript": "..."},
///     {"_id": "env_1", "_type": "environment", "parentId": "wrk_1", "name": "Base Environment", "data": {}},
///     {"_id": "env_2", "_type": "environment", "parentId": "env_1", "name": "Staging", "data": {"baseUrl": "..."}}
/// ] }
/// ```
///
/// 纯逻辑、不联网、不写文件（multipart 文件字段只保留路径字符串）。
/// 容错原则与 `PostmanImporter` 一致：缺字段 / 未知字段 / 未知 `_type` 给默认值或跳过并记 warning，
/// 绝不因为一条坏条目整份失败；只有超过大小上限、坏 JSON、顶层不是对象、不是 Insomnia 导出才返回 errors。
///
/// 版本差异的容错：
/// - `__export_format`：3 / 4 / 5 按同一套字段解析（v3 的 request / request_group / environment / workspace
///   结构与 v4 一致）；没写不报错；其它数字给 warning 后仍按这套结构尝试。
/// - 脚本：v4 / v5 的 request 用顶层 `preRequestScript` / `afterResponseScript` 字符串；
///   部分导出工具写成 Postman 风格的 `events: [{"listen": "prerequest" | "test", "script": {"exec": [...]}}]`，
///   这里两种都读，同类型脚本按出现顺序拼接。
/// - 认证：Insomnia 的 `authentication` 是嵌套对象（`{"type": "bearer", "token": "..."}`），与 Postman 的
///   参数数组不同；`disabled: true` 的认证整块跳过。
public enum InsomniaImporter {

    /// 文件大小上限：10 MB（与 App 层读文件上限一致；Core 解析入口再拦一次）。
    public static let maxFileBytes = 10 * 1024 * 1024
    /// 分组嵌套上限：超过的子树跳过并 warning（防病态输入打爆递归栈）。
    public static let maxNestingDepth = 32
    /// warnings 条数上限（去重后）；超过后末尾补一条省略提示。
    public static let maxWarnings = 500
    /// 没有 workspace 可归属时使用的默认集合名（也是孤儿内容在多个 workspace 之间没有归属时的落点）。
    public static let defaultCollectionName = "导入的 Insomnia"
    /// 支持的导出格式版本（都按同一套字段结构解析）。
    public static let knownExportFormats: ClosedRange<Int> = 3...5

    // MARK: - 公开入口

    /// 解析 Insomnia 导出 JSON 文本。
    public static func parse(jsonData: String) -> InsomniaImportResult {
        let ctx = Collector()
        if jsonData.utf8.count > maxFileBytes {
            ctx.error("文件超过 \(maxFileBytes / (1024 * 1024)) MB 上限，未导入")
            return ctx.build()
        }
        guard let data = jsonData.data(using: .utf8) else {
            ctx.error("无法把输入转成 UTF-8 文本")
            return ctx.build()
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            ctx.error("不是合法的 JSON：\(shortError(error))")
            return ctx.build()
        }
        guard let root = parsed as? [String: Any] else {
            ctx.error("顶层不是 JSON 对象，不是 Insomnia 导出文件")
            return ctx.build()
        }
        let rootType = (string(root["_type"]) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard rootType == "export" else {
            ctx.error("不是 Insomnia 导出文件：缺少 \"_type\": \"export\"")
            return ctx.build()
        }
        guard let rawResources = root["resources"] as? [Any] else {
            ctx.error("不是 Insomnia 导出文件：缺少 resources 数组")
            return ctx.build()
        }
        if let rawFormat = root["__export_format"] {
            if let format = intValue(rawFormat) {
                if !knownExportFormats.contains(format) {
                    ctx.warn("未知的导出格式版本（__export_format = \(format)），按 Insomnia v4 / v5 结构尝试解析")
                }
            } else {
                ctx.warn("__export_format 字段不是数字，按 Insomnia v4 / v5 结构尝试解析")
            }
        }

        // 1) 资源规范化：过滤非对象、统计未知类型
        var resources: [Resource] = []
        var badResourceCount = 0
        var unknownTypeCounts: [String: Int] = [:]
        for (index, raw) in rawResources.enumerated() {
            guard let dict = raw as? [String: Any] else {
                badResourceCount += 1
                continue
            }
            let type = (string(dict["_type"]) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            let id = string(dict["_id"]).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            let parentId = string(dict["parentId"]).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            let name = (string(dict["name"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            switch type {
            case "workspace", "request_group", "request", "environment":
                resources.append(Resource(index: index, dict: dict, id: id, parentId: parentId, type: type, name: name))
            default:
                unknownTypeCounts[type.isEmpty ? "(空)" : type, default: 0] += 1
            }
        }
        if badResourceCount > 0 {
            ctx.warn("跳过 \(badResourceCount) 条无法识别的资源（不是 JSON 对象）")
        }
        for type in unknownTypeCounts.keys.sorted() {
            ctx.warn("跳过 \(unknownTypeCounts[type] ?? 0) 条不支持的资源类型「\(type)」")
        }

        // 2) 环境先解析（不依赖 workspace 集合树；只借用 workspace 名字做前缀）
        let workspaces = collectWorkspaces(resources, ctx: ctx)

        // 3) 分组 / 请求挂树
        let groupResources = resources.filter { $0.type == "request_group" }

        var groupKeyByID: [String: String] = [:]
        for group in groupResources {
            guard let id = group.id else { continue }
            if groupKeyByID[id] != nil {
                ctx.warn("存在重复的分组 _id「\(id)」：后出现的分组按无法挂载处理")
                continue
            }
            groupKeyByID[id] = groupKey(group)
        }
        let workspaceKeys = Set(workspaces.map(\.key))

        var childrenByParent: [String: [Child]] = [:]
        var orphanChildren: [Child] = []
        for res in resources where res.type == "request_group" || res.type == "request" {
            let child: Child = res.type == "request_group" ? .group(res) : .request(res)
            guard let parentId = res.parentId else {
                orphanChildren.append(child)
                continue
            }
            if let parentGroupKey = groupKeyByID[parentId] {
                childrenByParent[parentGroupKey, default: []].append(child)
            } else if workspaceKeys.contains(workspaceKey(parentId)) {
                childrenByParent[workspaceKey(parentId), default: []].append(child)
            } else {
                if res.type == "request_group" {
                    ctx.warn("分组「\(res.name.isEmpty ? "未命名分组" : res.name)」的 parentId 找不到对应分组或工作区，已挂到根")
                } else {
                    ctx.warn("请求「\(res.name.isEmpty ? "未命名请求" : res.name)」的 parentId 找不到对应分组或工作区，已挂到根")
                }
                orphanChildren.append(child)
            }
        }
        orphanChildren.sort { childIndex($0) < childIndex($1) }

        // 4) 决定孤儿内容挂到哪个根：0 个 workspace → 默认集合；1 个 → 它；多个 → 单独一个「导入的 Insomnia」集合。
        var workspaceList = workspaces
        var usedCollectionNames = Set(workspaceList.map(\.name))
        var orphanTargetIndex: Int? // workspaceList 下标；nil = 需要单独建 fallback 集合
        if workspaceList.isEmpty {
            let fallback = WorkspaceInfo(key: workspaceKey("__default__"), name: uniqueName(defaultCollectionName, taken: &usedCollectionNames), index: -1)
            workspaceList.append(fallback)
            orphanTargetIndex = 0
        } else if workspaceList.count == 1 {
            orphanTargetIndex = 0
        } else {
            orphanTargetIndex = nil
        }

        var placedGroups = Set<String>()
        var flattened: [APIRequest] = []
        var collections: [CollectionGroup] = []

        func buildItems(_ children: [Child], path: [String], depth: Int, seedTag: String, into flattened: inout [APIRequest]) -> [CollectionItem] {
            var result: [CollectionItem] = []
            for child in children {
                switch child {
                case .group(let raw):
                    var groupName = raw.name
                    if groupName.isEmpty {
                        groupName = "未命名分组"
                        ctx.warn("有一个分组缺少名称，已命名为「未命名分组」")
                    }
                    let key = groupKey(raw)
                    if !placedGroups.insert(key).inserted {
                        ctx.warn("分组「\(groupName)」重复出现或存在循环引用，已跳过")
                        continue
                    }
                    let label = (path + [groupName]).joined(separator: "/")
                    if depth >= maxNestingDepth {
                        ctx.warn("分组嵌套超过 \(maxNestingDepth) 层，已跳过分组「\(label)」里的内容")
                        continue
                    }
                    let sub = buildItems(
                        childrenByParent[key] ?? [],
                        path: path + [groupName],
                        depth: depth + 1,
                        seedTag: seedTag,
                        into: &flattened
                    )
                    let group = CollectionGroup(
                        id: PostmanImporter.stableUUID("insomnia:group:\(seedTag)|grp#\(raw.index)"),
                        name: groupName,
                        items: sub
                    )
                    result.append(.group(group))
                case .request(let raw):
                    let request = mapRequest(raw, seedTag: seedTag, path: path, ctx: ctx)
                    result.append(.request(request))
                    flattened.append(request)
                }
            }
            return result
        }

        for (offset, workspace) in workspaceList.enumerated() {
            var rootChildren = childrenByParent[workspace.key] ?? []
            if orphanTargetIndex == offset, !orphanChildren.isEmpty {
                rootChildren += orphanChildren
                rootChildren.sort { childIndex($0) < childIndex($1) }
            }
            if rootChildren.isEmpty {
                if workspace.index >= 0 {
                    ctx.warn("工作区「\(workspace.name)」里没有分组或请求，未导入")
                }
                continue
            }
            let items = buildItems(rootChildren, path: [], depth: 0, seedTag: "ws#\(workspace.index)", into: &flattened)
            collections.append(CollectionGroup(
                id: PostmanImporter.stableUUID("insomnia:collection:\(workspace.name)"),
                name: workspace.name,
                items: items
            ))
        }

        // 5) 多个 workspace 时没有归属的孤儿内容，以及循环引用 / 断链的分组（parentId 链到不了任何 workspace）：挂到根并 warning。
        var fallbackItems: [CollectionItem] = []
        if orphanTargetIndex == nil, !orphanChildren.isEmpty {
            fallbackItems = buildItems(orphanChildren, path: [], depth: 0, seedTag: "orphan", into: &flattened)
        }
        // 能从 parentId 链走到某个 workspace 的分组（被嵌套上限跳过的子树仍挂在这里）不算「无家可归」的孤儿。
        let resourceByGroupID = Dictionary(groupResources.compactMap { group in group.id.map { ($0, group) } }, uniquingKeysWith: { first, _ in first })
        func reachesWorkspace(_ group: Resource) -> Bool {
            var cursor = group.parentId
            var visited = Set<String>()
            while let current = cursor, visited.insert(current).inserted {
                if workspaceKeys.contains(workspaceKey(current)) { return true }
                guard let parent = resourceByGroupID[current] else { return false }
                cursor = parent.parentId
            }
            return false
        }
        var leftoverItems: [CollectionItem] = []
        for group in groupResources where !placedGroups.contains(groupKey(group)) && !reachesWorkspace(group) {
            let shown = group.name.isEmpty ? "未命名分组" : group.name
            ctx.warn("分组「\(shown)」的 parentId 引用链无法到达工作区（可能是循环引用），已挂到根")
            leftoverItems.append(contentsOf: buildItems([.group(group)], path: [], depth: 0, seedTag: "orphan", into: &flattened))
        }
        if !fallbackItems.isEmpty || !leftoverItems.isEmpty {
            if workspaceList.count == 1, orphanTargetIndex == 0, !collections.isEmpty {
                collections[0].items.append(contentsOf: leftoverItems)
            } else {
                let fallbackName = uniqueName(defaultCollectionName, taken: &usedCollectionNames)
                collections.append(CollectionGroup(
                    id: PostmanImporter.stableUUID("insomnia:collection:\(fallbackName)"),
                    name: fallbackName,
                    items: fallbackItems + leftoverItems
                ))
            }
        }

        // 6) 环境
        var environments: [APIEnvironment] = []
        var usedEnvironmentNames = Set<String>()
        let environmentResources = resources.filter { $0.type == "environment" }
        var environmentByID: [String: Resource] = [:]
        for env in environmentResources {
            guard let id = env.id, environmentByID[id] == nil else { continue }
            environmentByID[id] = env
        }
        let workspaceNameByKey = Dictionary(uniqueKeysWithValues: workspaces.map { ($0.key, $0.name) })
        let prefixEnvironments = workspaces.count > 1

        for env in environmentResources {
            let envShownName = env.name.isEmpty ? "未命名环境" : env.name
            if boolValue(env.dict["isPrivate"]) == true {
                ctx.warn("环境「\(envShownName)」标记为私密（isPrivate）：未导入其变量值")
                continue
            }
            guard let rawData = env.dict["data"] as? [String: Any] else { continue }
            if rawData.isEmpty { continue } // 空的 base environment 直接跳过
            var baseName = env.name
            if baseName.isEmpty {
                baseName = "未命名环境"
                ctx.warn("有一个环境缺少名称，已命名为「未命名环境」")
            }
            // 沿 parentId 往上找所属 workspace（最多 16 层防环）
            var ownerName: String?
            var cursor = env.parentId
            var hops = 0
            while let current = cursor, hops < 16 {
                hops += 1
                if let name = workspaceNameByKey[workspaceKey(current)] {
                    ownerName = name
                    break
                }
                cursor = environmentByID[current]?.parentId
            }
            if prefixEnvironments, let ownerName {
                baseName = "\(ownerName) · \(baseName)"
            }
            let name = uniqueName(baseName, taken: &usedEnvironmentNames)
            var variables: [KeyValueItem] = []
            for key in rawData.keys.sorted() {
                let trimmedKey = key.trimmingCharacters(in: .whitespaces)
                guard !trimmedKey.isEmpty else {
                    ctx.warn("环境「\(name)」里有一个变量缺少 key，已跳过")
                    continue
                }
                guard let rawValue = rawData[key], !(rawValue is NSNull) else { continue }
                let converted = convertVariables(environmentValueText(rawValue))
                if containsTemplateTag(converted) {
                    ctx.warn("环境「\(name)」的变量「\(trimmedKey)」包含 Insomnia 模板标签（{% … %}）：tRequest 不支持，已原样保留")
                }
                let variableID = PostmanImporter.stableUUID("insomnia:environment:\(name)|var|\(trimmedKey)")
                if looksSensitiveKey(trimmedKey) && !converted.isEmpty {
                    ctx.warn("环境「\(name)」的变量「\(trimmedKey)」疑似凭证（名称含 token / password / secret / key 等）：值未导入（已留空，请手动填写或改用凭证引用）")
                    variables.append(KeyValueItem(id: variableID, key: trimmedKey, value: "", enabled: true))
                } else {
                    variables.append(KeyValueItem(id: variableID, key: trimmedKey, value: converted, enabled: true))
                }
            }
            environments.append(APIEnvironment(
                id: PostmanImporter.stableUUID("insomnia:environment:\(name)"),
                name: name,
                variables: variables
            ))
        }

        if collections.isEmpty && environments.isEmpty && !ctx.hasErrors {
            ctx.error("导出文件里没有可导入的内容（没有工作区、请求或环境）")
        }

        return ctx.build(collections: collections, requests: flattened, environments: environments)
    }

    // MARK: - 变量语法转换

    /// `{{ _.var }}` / `{{_.var}}` / `{{ _.a-b }}` → `{{var}}`；其它形式（`{{var}}`、`{{ var }}`）原样保留。
    ///
    /// Insomnia 的环境变量是 `{{ _.name }}`（`_` 代表当前环境），tRequest 的变量名不含 `_.` 前缀，
    /// 所以只转换带 `_.` 的写法；`{% … %}` 模板标签不是 `{{ }}`，不会被这条正则匹配到。
    public static func convertVariables(_ text: String) -> String {
        guard text.contains("{{"), let variableRegex else { return text }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return variableRegex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "{{$1}}")
    }

    private static let variableRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\{\{\s*_\.\s*([A-Za-z0-9_.\-]+)\s*\}\}"#
    )

    /// 是否含 Insomnia 模板标签 `{% … %}`（如 `{% response 'body', 'req_xxx', ... %}`、`{% uuid %}`）。
    static func containsTemplateTag(_ text: String) -> Bool {
        text.contains("{%")
    }

    // MARK: - 分组 / 请求树

    private struct Resource {
        let index: Int
        let dict: [String: Any]
        let id: String?
        let parentId: String?
        let type: String
        let name: String
    }

    private struct WorkspaceInfo {
        let key: String
        let name: String
        let index: Int
    }

    private enum Child {
        case group(Resource)
        case request(Resource)
    }

    private static func childIndex(_ child: Child) -> Int {
        switch child {
        case .group(let raw): return raw.index
        case .request(let raw): return raw.index
        }
    }

    private static func workspaceKey(_ id: String) -> String { "ws:\(id)" }

    private static func groupKey(_ resource: Resource) -> String {
        "grp:\(resource.id ?? "__noid_\(resource.index)")"
    }

    private static func collectWorkspaces(_ resources: [Resource], ctx: Collector) -> [WorkspaceInfo] {
        var taken = Set<String>()
        var result: [WorkspaceInfo] = []
        for resource in resources where resource.type == "workspace" {
            var base = resource.name
            if base.isEmpty {
                base = "未命名工作区"
                ctx.warn("有一个工作区缺少名称，已命名为「未命名工作区」")
            }
            let name = uniqueName(base, taken: &taken)
            let key = workspaceKey(resource.id ?? "__noid_\(resource.index)")
            result.append(WorkspaceInfo(key: key, name: name, index: resource.index))
        }
        return result
    }

    /// 结果内名字去重：重名追加「 2」「 3」…。
    private static func uniqueName(_ raw: String, taken: inout Set<String>) -> String {
        let stem = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = stem.isEmpty ? "未命名" : stem
        var candidate = base
        var suffix = 2
        while taken.contains(candidate) {
            candidate = "\(base) \(suffix)"
            suffix += 1
        }
        taken.insert(candidate)
        return candidate
    }

    // MARK: - 单个请求

    private static func mapRequest(_ raw: Resource, seedTag: String, path: [String], ctx: Collector) -> APIRequest {
        let dict = raw.dict
        let idSeed = "insomnia:request:\(seedTag)|req#\(raw.index)"

        let rawMethod = (string(dict["method"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let method = HTTPMethod(rawValue: rawMethod.uppercased()) ?? .get

        // 请求里任何字段出现 `{% … %}` 就记一次（最后汇总成一条 warning，原文保留）。
        var sawTemplateTag = false
        func convert(_ text: String) -> String {
            let converted = convertVariables(text)
            if containsTemplateTag(converted) { sawTemplateTag = true }
            return converted
        }

        let url = convert((string(dict["url"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines))

        var name = raw.name
        if name.isEmpty {
            name = url.isEmpty ? "未命名请求" : "\(method.rawValue) \(url)"
            ctx.warn("有一条请求缺少名称，已命名为「\(name)」")
        }
        let label = (path + [name]).joined(separator: "/")
        if !rawMethod.isEmpty, HTTPMethod(rawValue: rawMethod.uppercased()) == nil {
            ctx.warn("请求「\(label)」使用了不支持的方法「\(rawMethod)」，已按 GET 导入")
        }
        if url.isEmpty {
            ctx.warn("请求「\(label)」没有 URL")
        }

        var request = APIRequest(id: PostmanImporter.stableUUID(idSeed), name: name, method: method, url: url)

        // query 参数：parameters 数组（insomnia: [{name, value, disabled, id}]）
        if let parameters = dict["parameters"] as? [Any] {
            var index = 0
            for entry in parameters {
                guard let d = entry as? [String: Any] else { continue }
                if boolValue(d["disabled"]) == true { continue }
                let key = convert(string(d["name"]) ?? "").trimmingCharacters(in: .whitespaces)
                if key.isEmpty { continue }
                let value = convert(string(d["value"]) ?? "")
                request.queryItems.append(KeyValueItem(
                    id: PostmanImporter.stableUUID("\(idSeed)|query#\(index)"),
                    key: key,
                    value: value,
                    enabled: true
                ))
                index += 1
            }
        }

        // 请求头：headers 数组（insomnia: [{name, value, disabled}]）
        if let headers = dict["headers"] as? [Any] {
            var index = 0
            for entry in headers {
                guard let d = entry as? [String: Any] else { continue }
                if boolValue(d["disabled"]) == true { continue }
                let key = convert(string(d["name"]) ?? "").trimmingCharacters(in: .whitespaces)
                if key.isEmpty { continue }
                let value = convert(string(d["value"]) ?? "")
                request.headers.append(KeyValueItem(
                    id: PostmanImporter.stableUUID("\(idSeed)|header#\(index)"),
                    key: key,
                    value: value,
                    enabled: true
                ))
                index += 1
            }
        }
        let explicitContentType = request.headers.last {
            $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame
        }?.value

        // 请求体
        request.body = mapBody(
            dict["body"],
            idSeed: "\(idSeed)|body",
            explicitContentType: explicitContentType,
            label: label,
            convert: convert,
            ctx: ctx
        )

        // 认证
        mapAuthentication(
            dict["authentication"],
            request: &request,
            idSeed: "\(idSeed)|auth",
            label: label,
            convert: convert,
            ctx: ctx
        )

        // 脚本：顶层 preRequestScript / afterResponseScript（v4 / v5）+ events 数组（部分导出工具）
        mapScripts(dict, request: &request, label: label, ctx: ctx)

        if sawTemplateTag {
            ctx.warn("请求「\(label)」包含 Insomnia 模板标签（{% … %}，如引用其它响应 / 动态值）：tRequest 不支持，已原样保留文本，发送前请替换")
        }
        return request
    }

    // MARK: - 请求体

    private static func mapBody(
        _ raw: Any?,
        idSeed: String,
        explicitContentType: String?,
        label: String,
        convert: (String) -> String,
        ctx: Collector
    ) -> RequestBody {
        guard let dict = raw as? [String: Any] else { return .none }
        let mimeRaw = (string(dict["mimeType"]) ?? "").trimmingCharacters(in: .whitespaces)
        if mimeRaw.isEmpty {
            if let text = string(dict["text"]), !text.isEmpty {
                ctx.warn("请求「\(label)」的请求体缺少 mimeType，已按 text/plain 导入")
                return .raw(text: convert(text), contentType: "text/plain")
            }
            if let params = dict["params"] as? [Any], !params.isEmpty {
                ctx.warn("请求「\(label)」的请求体缺少 mimeType，已按无请求体导入")
            }
            return .none
        }
        let mime = mimeRaw.lowercased()
        let baseMime = mime.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? mime

        switch baseMime {
        case "application/x-www-form-urlencoded":
            guard let params = dict["params"] as? [Any] else { return .none }
            var items: [KeyValueItem] = []
            var index = 0
            for entry in params {
                guard let d = entry as? [String: Any] else { continue }
                if boolValue(d["disabled"]) == true { continue }
                let key = convert(string(d["name"]) ?? "").trimmingCharacters(in: .whitespaces)
                if key.isEmpty { continue }
                let value = convert(string(d["value"]) ?? "")
                items.append(KeyValueItem(
                    id: PostmanImporter.stableUUID("\(idSeed)|field#\(index)"),
                    key: key,
                    value: value,
                    enabled: true
                ))
                index += 1
            }
            return items.isEmpty ? .none : .formUrlEncoded(items)

        case "multipart/form-data":
            guard let params = dict["params"] as? [Any] else { return .none }
            var parts: [MultipartPart] = []
            for entry in params {
                guard let d = entry as? [String: Any] else { continue }
                if boolValue(d["disabled"]) == true { continue }
                let key = convert(string(d["name"]) ?? "").trimmingCharacters(in: .whitespaces)
                if key.isEmpty {
                    ctx.warn("请求「\(label)」有一个表单字段缺少 name，已跳过")
                    continue
                }
                let fieldType = (string(d["type"]) ?? "text").trimmingCharacters(in: .whitespaces).lowercased()
                if fieldType == "file" {
                    let paths = multipartFilePaths(d)
                    if paths.isEmpty {
                        ctx.warn("请求「\(label)」的文件字段「\(key)」没有文件路径，已跳过")
                        continue
                    }
                    if paths.count > 1 {
                        ctx.warn("请求「\(label)」的文件字段「\(key)」有 \(paths.count) 个文件：只导入第一个")
                    }
                    let contentType = string(d["contentType"])?.trimmingCharacters(in: .whitespaces)
                    parts.append(.file(
                        name: key,
                        path: convert(paths[0]),
                        contentType: (contentType?.isEmpty ?? true) ? nil : contentType
                    ))
                } else {
                    parts.append(.text(name: key, value: convert(string(d["value"]) ?? "")))
                }
            }
            return parts.isEmpty ? .none : .multipart(parts)

        case "application/octet-stream":
            let fileName = multipartFilePaths(dict).first
            let suffix = fileName.map { "（文件：\($0)）" } ?? ""
            ctx.warn("请求「\(label)」的请求体是二进制文件（application/octet-stream\(suffix)）：不支持导入，已按无请求体导入")
            return .none

        default:
            let text = string(dict["text"]) ?? ""
            if text.isEmpty { return .none }
            // Content-Type 头显式写了就用它；否则用 Insomnia 的 mimeType（含 charset 等参数原样保留）。
            let contentType: String
            if let explicit = explicitContentType?.trimmingCharacters(in: .whitespaces), !explicit.isEmpty {
                contentType = explicit
            } else {
                contentType = mimeRaw
            }
            return .raw(text: convert(text), contentType: contentType)
        }
    }

    /// multipart 文件字段的路径：Insomnia 存 `fileName`（字符串或字符串数组）；个别导出写进 `value`。
    private static func multipartFilePaths(_ dict: [String: Any]) -> [String] {
        for key in ["fileName", "value"] {
            if let single = string(dict[key])?.trimmingCharacters(in: .whitespacesAndNewlines), !single.isEmpty {
                return [single]
            }
            if let array = dict[key] as? [Any] {
                let paths = array.compactMap { string($0)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if !paths.isEmpty { return paths }
            }
        }
        return []
    }

    // MARK: - 认证

    private static func mapAuthentication(
        _ raw: Any?,
        request: inout APIRequest,
        idSeed: String,
        label: String,
        convert: (String) -> String,
        ctx: Collector
    ) {
        guard let dict = raw as? [String: Any] else { return }
        if boolValue(dict["disabled"]) == true { return }
        let type = (string(dict["type"]) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        switch type {
        case "", "none":
            return

        case "bearer":
            let token = convert(string(dict["token"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let prefixRaw = string(dict["prefix"])?.trimmingCharacters(in: .whitespaces)
            let prefix: String = (prefixRaw?.isEmpty ?? true) ? "Bearer" : (prefixRaw ?? "Bearer")
            if token.isEmpty {
                ctx.warn("请求「\(label)」使用 bearer 认证但没有 token：请手动配置认证")
            } else if containsPlaceholder(token) {
                appendHeaderIfAbsent(name: "Authorization", value: "\(prefix) \(token)", to: &request, seed: "\(idSeed)|auto")
                ctx.warn("请求「\(label)」的 bearer token 是变量占位符（{{token}} → Authorization 请求头），已保留为 Authorization 请求头")
            } else {
                ctx.warn("请求「\(label)」使用 bearer 认证（token 为明文）：未写入请求，请改用凭证仓库手动配置认证")
            }

        case "apikey":
            let keyName = convert(string(dict["key"]) ?? "").trimmingCharacters(in: .whitespaces)
            let value = convert(string(dict["value"]) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let addTo = (string(dict["addTo"]) ?? "header").trimmingCharacters(in: .whitespaces).lowercased()
            if keyName.isEmpty || value.isEmpty {
                ctx.warn("请求「\(label)」使用 apikey 认证但缺少 key / value：请手动配置认证")
            } else if !containsPlaceholder(value) {
                ctx.warn("请求「\(label)」的 apikey 认证值为明文：未写入请求，请改用凭证仓库手动配置认证")
            } else if addTo == "query" {
                request.queryItems.append(KeyValueItem(
                    id: PostmanImporter.stableUUID("\(idSeed)|apikey"),
                    key: keyName,
                    value: value,
                    enabled: true
                ))
                ctx.warn("请求「\(label)」的 apikey 是变量占位符，已保留为 query 参数「\(keyName)」")
            } else if addTo == "cookie" {
                ctx.warn("请求「\(label)」的 apikey 认证要写进 Cookie（addTo: cookie）：不支持导入，请手动配置")
            } else {
                appendHeaderIfAbsent(name: keyName, value: value, to: &request, seed: "\(idSeed)|auto")
                ctx.warn("请求「\(label)」的 apikey 是变量占位符，已保留为请求头「\(keyName)」")
            }

        case "basic":
            ctx.warn("请求「\(label)」使用 basic 认证：请在凭证仓库配置 Basic 凭证后引用（不写入明文）")

        case "digest":
            ctx.warn("请求「\(label)」使用 digest 认证：tRequest 不支持 Digest，请手动配置")

        case "oauth2":
            // OAuth2 的配置（授权地址 / 令牌地址 / clientId / scope 等）在 tRequest 里属于凭证仓库的 OAuth2 凭证，
            // 项目文件只放凭证引用，所以这里不写任何东西；只把非敏感字段摘要进 warning，方便用户照着重填。
            let summary = describeOAuth2(dict, isOAuth1: false)
            ctx.warn("请求「\(label)」使用 oauth2 认证（\(summary)）：tRequest 的 OAuth2 配置保存在凭证仓库，未导入明文；请在凭证仓库新建 OAuth2 凭证后在请求的认证 tab 引用")

        case "oauth1":
            let summary = describeOAuth2(dict, isOAuth1: true)
            ctx.warn("请求「\(label)」使用 oauth1 认证（\(summary)）：tRequest 凭证仓库不支持 OAuth 1.0，未导入，请手动配置")

        default:
            ctx.warn("请求「\(label)」使用 \(type) 认证：暂不支持导入，请手动配置")
        }
    }

    /// OAuth2 / OAuth1 的非敏感配置摘要（绝不读取 token / clientSecret / password 等敏感字段）。
    private static func describeOAuth2(_ dict: [String: Any], isOAuth1: Bool) -> String {
        var parts: [String] = []
        let grantType = string(dict["grantType"])?.trimmingCharacters(in: .whitespaces)
        if let grantType, !grantType.isEmpty { parts.append("grantType: \(grantType)") }
        if let authorizationURL = string(dict["authorizationUrl"])?.trimmingCharacters(in: .whitespaces), !authorizationURL.isEmpty {
            parts.append("授权地址: \(authorizationURL)")
        }
        if let accessTokenURL = string(dict["accessTokenUrl"])?.trimmingCharacters(in: .whitespaces), !accessTokenURL.isEmpty {
            parts.append("令牌地址: \(accessTokenURL)")
        }
        if isOAuth1 {
            if let consumerKey = string(dict["consumerKey"])?.trimmingCharacters(in: .whitespaces), !consumerKey.isEmpty {
                parts.append("consumerKey: \(consumerKey)")
            }
        } else {
            if let clientId = string(dict["clientId"])?.trimmingCharacters(in: .whitespaces), !clientId.isEmpty {
                parts.append("clientId: \(clientId)")
            }
            if let scope = string(dict["scope"])?.trimmingCharacters(in: .whitespaces), !scope.isEmpty {
                parts.append("scope: \(scope)")
            }
            if let redirectURL = string(dict["redirectUrl"])?.trimmingCharacters(in: .whitespaces), !redirectURL.isEmpty {
                parts.append("redirectUrl: \(redirectURL)")
            }
        }
        return parts.isEmpty ? "无可映射字段" : parts.joined(separator: "，")
    }

    private static func appendHeaderIfAbsent(name: String, value: String, to request: inout APIRequest, seed: String) {
        if request.headers.contains(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame }) { return }
        request.headers.append(KeyValueItem(
            id: PostmanImporter.stableUUID("\(seed)|\(name)"),
            key: name,
            value: value,
            enabled: true
        ))
    }

    private static func containsPlaceholder(_ text: String) -> Bool {
        text.contains("{{")
    }

    // MARK: - 脚本

    /// 脚本里有没有 tRequest 脚本沙箱（request / env / context / console 等）提供不了的东西：
    /// Insomnia 宿主 API（`insomnia.*`）、Node 专属（`module.exports` / `__dirname` / `__filename`）、
    /// 不在白名单的模块或动态 `require`。判定细节见 `InsomniaScriptAnalyzer`。
    ///
    /// **白名单 `require` 不算**：`require('crypto-js')` 这类只用沙箱内置模块（`ScriptStdlib.moduleNames`）
    /// 的脚本可以照搬，所以以前「含 `require(` 就整段跳过」的规则已改成按模块名判定。
    static func usesInsomniaOnlyAPI(_ script: String) -> Bool {
        !InsomniaScriptAnalyzer.analyze(script).isImportable
    }

    /// 一条已规整（CRLF→LF）的脚本：按静态分析结果照搬或跳过 + warning。
    private static func applyScript(
        _ script: String,
        phase: String,
        sandboxObjects: String,
        label: String,
        ctx: Collector,
        assign: (String) -> Void
    ) {
        switch InsomniaScriptAnalyzer.analyze(script) {
        case .importable(let modules):
            assign(script)
            if modules.isEmpty {
                ctx.warn("请求「\(label)」的\(phase)脚本已按原样导入（只提供 \(sandboxObjects) 等沙箱接口，insomnia.* API 不可用）")
            } else {
                ctx.warn("请求「\(label)」的\(phase)脚本已按原样导入（使用沙箱内置模块：\(modules.joined(separator: ", "))；只提供 \(sandboxObjects) 等沙箱接口，insomnia.* API 不可用）")
            }
        case .incompatible(let reason):
            ctx.warn("请求「\(label)」的\(phase)脚本用到了 Insomnia / Node 专属 API（\(reason.summary)）：tRequest 脚本沙箱不提供，未导入")
        }
    }

    private static func mapScripts(_ dict: [String: Any], request: inout APIRequest, label: String, ctx: Collector) {
        var preScripts: [String] = []
        var postScripts: [String] = []

        if let pre = string(dict["preRequestScript"])?.trimmingCharacters(in: .whitespacesAndNewlines), !pre.isEmpty {
            preScripts.append(pre)
        }
        if let after = string(dict["afterResponseScript"])?.trimmingCharacters(in: .whitespacesAndNewlines), !after.isEmpty {
            postScripts.append(after)
        }
        // 容错：部分导出工具写成 Postman 风格的 events 数组。
        if let events = dict["events"] as? [Any] {
            for entry in events {
                guard let event = entry as? [String: Any] else { continue }
                let listen = (string(event["listen"]) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
                var text = ""
                if let scriptDict = event["script"] as? [String: Any] {
                    if let lines = scriptDict["exec"] as? [String] {
                        text = lines.joined(separator: "\n")
                    } else if let single = scriptDict["exec"] as? String {
                        text = single
                    }
                } else if let single = event["script"] as? String {
                    text = single
                }
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                switch listen {
                case "prerequest": preScripts.append(text)
                case "test": postScripts.append(text)
                default:
                    ctx.warn("请求「\(label)」有未知的脚本事件「\(listen.isEmpty ? "(空)" : listen)」：已跳过")
                }
            }
        }

        if !preScripts.isEmpty {
            let script = normalizedScript(preScripts.joined(separator: "\n\n"))
            applyScript(script, phase: "前置", sandboxObjects: "request / env / context / console", label: label, ctx: ctx) {
                request.preRequestScript = $0
            }
        }
        if !postScripts.isEmpty {
            let script = normalizedScript(postScripts.joined(separator: "\n\n"))
            applyScript(script, phase: "后置", sandboxObjects: "response / request / env / context / console", label: label, ctx: ctx) {
                request.postResponseScript = $0
            }
        }
    }

    private static func normalizedScript(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    // MARK: - 环境辅助

    /// 环境 `data` 里的值统一转成字符串：字符串原样（再做变量语法转换）；数字 / 布尔转文本；对象 / 数组存成 JSON 文本。
    private static func environmentValueText(_ value: Any) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return ""
    }

    /// 键名疑似凭证的变量：值不写进项目文件（环境变量进 Git），留空 + warning。
    static func looksSensitiveKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        let tokens = [
            "password", "passwd", "secret", "token",
            "api_key", "apikey", "api-key",
            "access_key", "accesskey", "access-key",
            "private_key", "privatekey", "private-key",
            "authorization", "credential"
        ]
        return tokens.contains { lower.contains($0) }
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

    private static func intValue(_ any: Any?) -> Int? {
        if let number = any as? NSNumber { return number.intValue }
        if let text = any as? String { return Int(text.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func boolValue(_ any: Any?) -> Bool? {
        if let number = any as? NSNumber { return number.boolValue }
        if let flag = any as? Bool { return flag }
        return nil
    }

    private static func shortError(_ error: Error) -> String {
        let text = error.localizedDescription
        return text.count > 160 ? String(text.prefix(160)) + "…" : text
    }

    // MARK: - 结果收集

    private final class Collector {
        private var warnings: [String] = []
        private var errors: [String] = []
        private var seenWarnings = Set<String>()
        private var droppedWarnings = 0

        func warn(_ message: String) {
            guard seenWarnings.insert(message).inserted else { return }
            if warnings.count >= InsomniaImporter.maxWarnings {
                droppedWarnings += 1
                return
            }
            warnings.append(message)
        }

        func error(_ message: String) {
            errors.append(message)
        }

        var hasErrors: Bool { !errors.isEmpty }

        func build(
            collections: [CollectionGroup] = [],
            requests: [APIRequest] = [],
            environments: [APIEnvironment] = []
        ) -> InsomniaImportResult {
            var finalWarnings = warnings
            if droppedWarnings > 0 {
                finalWarnings.append("还有 \(droppedWarnings) 条警告未列出（超过 \(InsomniaImporter.maxWarnings) 条上限）")
            }
            return InsomniaImportResult(
                collections: collections,
                requests: requests,
                environments: environments,
                warnings: finalWarnings,
                errors: errors
            )
        }
    }
}
