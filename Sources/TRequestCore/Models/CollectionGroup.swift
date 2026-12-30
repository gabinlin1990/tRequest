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
public struct CollectionGroup: Codable, Identifiable, Hashable, Sendable {
    public var schemaVersion: Int
    public var id: UUID
    public var name: String
    public var items: [CollectionItem]

    public init(
        schemaVersion: Int = 1,
        id: UUID = UUID(),
        name: String = "New Collection",
        items: [CollectionItem] = []
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.items = items
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, id, name, items
    }

    /// 容忍解码：缺字段给默认值，未知字段忽略。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = (try? container.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 1
        self.id = (try? container.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        self.name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? "New Collection"
        self.items = (try? container.decodeIfPresent([CollectionItem].self, forKey: .items)) ?? []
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
