import Foundation

/// 集合里的一项：要么是一条请求，要么是一个子分组。
public enum CollectionItem: Codable, Hashable, Sendable {
    case request(APIRequest)
    case group(CollectionGroup)

    public var request: APIRequest? {
        if case .request(let request) = self { return request }
        return nil
    }

    public var group: CollectionGroup? {
        if case .group(let group) = self { return group }
        return nil
    }

    public var displayName: String {
        switch self {
        case .request(let request): return request.name
        case .group(let group): return group.name
        }
    }

    enum CodingKeys: String, CodingKey {
        case type, request, group
        // 无 type 时的兜底判别字段
        case name, items, method, url
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let declaredType = (try? container.decodeIfPresent(String.self, forKey: .type))?.lowercased()

        if declaredType == "request", let request = try? container.decodeIfPresent(APIRequest.self, forKey: .request) {
            self = .request(request)
            return
        }
        if declaredType == "group", let group = try? container.decodeIfPresent(CollectionGroup.self, forKey: .group) {
            self = .group(group)
            return
        }
        // 未声明 type：按字段特征猜。
        if container.contains(.items) || container.contains(.group) {
            if let group = try? container.decodeIfPresent(CollectionGroup.self, forKey: .group) {
                self = .group(group)
                return
            }
        }
        if container.contains(.url) || container.contains(.method) {
            if let request = try? container.decodeIfPresent(APIRequest.self, forKey: .request) {
                self = .request(request)
                return
            }
            if let request = try? APIRequest(from: decoder) {
                self = .request(request)
                return
            }
        }
        // 最后兜底：什么都解析不出来时丢成空请求，避免整棵树加载失败。
        self = .request(APIRequest(name: (try? container.decodeIfPresent(String.self, forKey: .name)) ?? "Unknown"))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .request(let request):
            try container.encode("request", forKey: .type)
            try container.encode(request, forKey: .request)
        case .group(let group):
            try container.encode("group", forKey: .type)
            try container.encode(group, forKey: .group)
        }
    }
}

/// 集合 / 分组。一个集合对应 `collections/<id>.json` 一个文件，便于 Git 合并。
///
/// 集合和分组（递归嵌套）共用这个类型，所以下面三个字段在**集合根**和**任意分组**上都可用：
/// - `variables`：集合 / 分组级变量（多级变量作用域的一层；`KeyValueItem.isSecret` 的条目真值不进仓库文件）；
/// - `headers`：集合 / 分组级默认请求头（请求默认继承，同名后者覆盖前者，见 `RequestInheritance`）；
/// - `auth`：集合 / 分组级认证（请求自己的 `auth` 是 `.none` 时由近及远继承，见 `RequestInheritance`）。
///
/// 三者都是可选的：nil（或空数组 / `.none`）编码**不写键**，旧项目文件字节保持原样；`schemaVersion` 不变。
public struct CollectionGroup: Codable, Identifiable, Hashable, Sendable {
    public var schemaVersion: Int
    public var id: UUID
    public var name: String
    public var items: [CollectionItem]
    /// 集合 / 分组级变量（nil = 没配置）。
    public var variables: [KeyValueItem]?
    /// 集合 / 分组级默认请求头（nil = 没配置）。
    public var headers: [KeyValueItem]?
    /// 集合 / 分组级认证（nil 或 `.none` = 没配置）。
    public var auth: APIAuthRef?

    public init(
        schemaVersion: Int = 1,
        id: UUID = UUID(),
        name: String = "New Collection",
        items: [CollectionItem] = [],
        variables: [KeyValueItem]? = nil,
        headers: [KeyValueItem]? = nil,
        auth: APIAuthRef? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.items = items
        // nil / 空数组 / .none 一律归一成 nil：编码不写键、等价比较也一致。
        self.variables = (variables?.isEmpty ?? true) ? nil : variables
        self.headers = (headers?.isEmpty ?? true) ? nil : headers
        self.auth = (auth?.isNone ?? true) ? nil : auth
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, items
        case variables, headers, auth
    }

    /// 容忍解码：缺字段给默认值，未知字段忽略；`variables` / `headers` / `auth` 缺字段或类型不对回退 nil。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? "New Collection"
        self.items = (try? container.decodeIfPresent([CollectionItem].self, forKey: .items)) ?? []
        let decodedVariables = (try? container.decodeIfPresent([KeyValueItem].self, forKey: .variables)) ?? nil
        self.variables = (decodedVariables?.isEmpty ?? true) ? nil : decodedVariables
        let decodedHeaders = (try? container.decodeIfPresent([KeyValueItem].self, forKey: .headers)) ?? nil
        self.headers = (decodedHeaders?.isEmpty ?? true) ? nil : decodedHeaders
        let decodedAuth = (try? container.decodeIfPresent(APIAuthRef.self, forKey: .auth)) ?? nil
        self.auth = (decodedAuth?.isNone ?? true) ? nil : decodedAuth
    }

    /// 只有非 nil / 非空的字段才写盘：旧项目（没有这些字段）的集合 JSON 字节保持原样。
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(items, forKey: .items)
        if let variables, !variables.isEmpty {
            try container.encode(variables, forKey: .variables)
        }
        if let headers, !headers.isEmpty {
            try container.encode(headers, forKey: .headers)
        }
        if let auth, !auth.isNone {
            try container.encode(auth, forKey: .auth)
        }
    }
}

// MARK: - 树遍历便利方法

extension CollectionGroup {
    /// 深度优先列出所有请求（带所在分组路径，便于侧栏显示）。
    public func flattenedRequests(path: [String] = []) -> [(path: [String], request: APIRequest)] {
        var result: [(path: [String], request: APIRequest)] = []
        for item in items {
            switch item {
            case .request(let request):
                result.append((path, request))
            case .group(let group):
                result.append(contentsOf: group.flattenedRequests(path: path + [group.name]))
            }
        }
        return result
    }

    /// 就地改写匹配的请求，返回是否命中。
    @discardableResult
    public mutating func updateRequest(_ request: APIRequest) -> Bool {
        for index in items.indices {
            switch items[index] {
            case .request(let existing):
                if existing.id == request.id {
                    items[index] = .request(request)
                    return true
                }
            case .group(var group):
                if group.updateRequest(request) {
                    items[index] = .group(group)
                    return true
                }
            }
        }
        return false
    }
}
