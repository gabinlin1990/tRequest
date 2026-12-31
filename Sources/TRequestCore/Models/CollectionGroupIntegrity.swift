import Foundation

/// 集合树的完整性告警：树是**单父树**——每个分组 / 请求在整个项目里只能出现一次（单一归属）。
///
/// `CollectionGroup.treeIntegrityIssues()` / `treeIntegrityIssues(in:)` 扫描整棵树 / 全部集合，
/// 把违反不变量的地方逐条列出来；`normalized()` / `dedupedCollections(_:)` 做容错修复（保留首次出现）。
/// 不变量：
/// 1. 集合 id 全项目唯一；
/// 2. 分组 id 全项目唯一（分组不能同时挂在两个父分组 / 两个集合下）；
/// 3. 请求 id 全项目唯一（同一请求不能挂在多处 = 不能有多父）；
/// 4. 分组 id 与请求 id 不冲突（选中 / 行内改名 / 拖拽都按 id 定位，撞 id 会串行）。
public enum TreeIntegrityIssue: Equatable, Hashable, Sendable, CustomStringConvertible {
    /// 同一个集合 id 出现了 `count` 次（重复的集合文件 / 导入撞 id）。
    case duplicateCollectionID(UUID, count: Int)
    /// 同一个分组 id 出现了 `count` 次（分组被挂在多处 / 嵌套撞 id）。
    case duplicateGroupID(UUID, count: Int)
    /// 同一条请求 id 出现了 `count` 次（同一请求挂在多个分组 / 多个位置 = 多父）。
    case duplicateRequestID(UUID, count: Int)
    /// 一个 id 既是分组又是请求（定位会串）。
    case groupAndRequestShareID(UUID)

    public var description: String {
        switch self {
        case .duplicateCollectionID(let id, let count):
            return "duplicate collection id \(id.uuidString) ×\(count)"
        case .duplicateGroupID(let id, let count):
            return "duplicate group id \(id.uuidString) ×\(count)"
        case .duplicateRequestID(let id, let count):
            return "duplicate request id \(id.uuidString) ×\(count)"
        case .groupAndRequestShareID(let id):
            return "group and request share id \(id.uuidString)"
        }
    }
}

extension CollectionGroup {

    // MARK: - 单父树不变量检查

    /// 检查这一棵集合树（集合自身 + 全部分组 / 请求）的重复 id。
    /// 只查树内部；跨集合的重复用 `treeIntegrityIssues(in:)`。
    public func treeIntegrityIssues() -> [TreeIntegrityIssue] {
        var groupCounts: [UUID: Int] = [:]
        var requestCounts: [UUID: Int] = [:]
        var order: [UUID] = []
        var seen = Set<UUID>()

        func note(_ id: UUID, isGroup: Bool) {
            if seen.insert(id).inserted { order.append(id) }
            if isGroup { groupCounts[id, default: 0] += 1 } else { requestCounts[id, default: 0] += 1 }
        }
        func walk(_ items: [CollectionItem]) {
            for item in items {
                switch item {
                case .request(let request):
                    note(request.id, isGroup: false)
                case .group(let group):
                    note(group.id, isGroup: true)
                    walk(group.items)
                }
            }
        }
        // 集合自身也算一个分组 id（嵌套分组撞集合 id 同样会串）
        note(id, isGroup: true)
        walk(items)

        var issues: [TreeIntegrityIssue] = []
        for id in order {
            let groups = groupCounts[id] ?? 0
            let requests = requestCounts[id] ?? 0
            if groups > 1 {
                issues.append(.duplicateGroupID(id, count: groups))
            }
            if requests > 1 {
                issues.append(.duplicateRequestID(id, count: requests))
            }
            if groups > 0, requests > 0 {
                issues.append(.groupAndRequestShareID(id))
            }
        }
        return issues
    }

    /// 检查整个项目（全部集合）：集合 id、分组 id、请求 id 都必须全项目唯一（单父归属）。
    /// 顺序稳定：先按集合顺序报集合重复，再按首次出现顺序报分组 / 请求重复。
    public static func treeIntegrityIssues(in collections: [CollectionGroup]) -> [TreeIntegrityIssue] {
        var collectionCounts: [UUID: Int] = [:]
        var groupCounts: [UUID: Int] = [:]
        var requestCounts: [UUID: Int] = [:]
        var order: [UUID] = []
        var seen = Set<UUID>()

        func note(_ id: UUID, kind: KindOfID) {
            if seen.insert(id).inserted { order.append(id) }
            switch kind {
            case .group: groupCounts[id, default: 0] += 1
            case .request: requestCounts[id, default: 0] += 1
            }
        }
        func walk(_ items: [CollectionItem]) {
            for item in items {
                switch item {
                case .request(let request):
                    note(request.id, kind: .request)
                case .group(let group):
                    note(group.id, kind: .group)
                    walk(group.items)
                }
            }
        }
        for collection in collections {
            collectionCounts[collection.id, default: 0] += 1
            if seen.insert(collection.id).inserted { order.append(collection.id) }
            walk(collection.items)
        }

        var issues: [TreeIntegrityIssue] = []
        var reportedCollections = Set<UUID>()
        for collection in collections where reportedCollections.insert(collection.id).inserted {
            if let count = collectionCounts[collection.id], count > 1 {
                issues.append(.duplicateCollectionID(collection.id, count: count))
            }
        }
        for id in order {
            let collectionCount = collectionCounts[id] ?? 0
            let groups = groupCounts[id] ?? 0
            let requests = requestCounts[id] ?? 0
            // 集合自身也算一个分组 id（嵌进内层的分组撞集合 id 同样会串）；集合 id 本身就重复的
            // 已经在上面报过 duplicateCollectionID，这里不再重复报。
            let groupLike = groups + collectionCount
            if groupLike > 1, collectionCount <= 1 {
                issues.append(.duplicateGroupID(id, count: groupLike))
            }
            if requests > 1 {
                issues.append(.duplicateRequestID(id, count: requests))
            }
            if groupLike > 0, requests > 0 {
                issues.append(.groupAndRequestShareID(id))
            }
        }
        return issues
    }

    /// 走树时记录 id 的种类（分组 / 请求）。
    private enum KindOfID { case group, request }

    /// 整棵树（集合自身 + 所有分组 / 请求）用到的全部 id。导入避让 / 查重用。
    public func treeIDs() -> Set<UUID> {
        var result: Set<UUID> = [id]
        func walk(_ items: [CollectionItem]) {
            for item in items {
                switch item {
                case .request(let request):
                    result.insert(request.id)
                case .group(let group):
                    result.insert(group.id)
                    walk(group.items)
                }
            }
        }
        walk(items)
        return result
    }

    /// 整个项目（全部集合）用到的全部 id。
    public static func treeIDs(in collections: [CollectionGroup]) -> Set<UUID> {
        var result = Set<UUID>()
        for collection in collections {
            result.formUnion(collection.treeIDs())
        }
        return result
    }

    // MARK: - 容错修复（去重，保留首次出现）

    /// 归一成一棵单父树：深度优先遍历，重复出现的分组（整棵子树）和重复出现的请求只保留**第一处**，
    /// 后面的丢掉；与已出现 id 冲突的分组 / 请求同样丢掉（保留先出现的那个）。
    /// 已经是单父树时原样返回（幂等）。
    public func normalized() -> CollectionGroup {
        var seen: Set<UUID> = [id]
        var copy = self
        copy.items = Self.normalizeItems(items, seen: &seen)
        return copy
    }

    /// 整个项目去重：集合 id 重复时只留第一个集合；每个集合内部再按 DFS 去重。
    /// 跨集合的请求 / 分组 id 重复也只保留第一次出现的那处（单父归属）。
    /// 已经是单父树时原样返回（幂等）。
    public static func dedupedCollections(_ collections: [CollectionGroup]) -> [CollectionGroup] {
        var seen = Set<UUID>()
        var result: [CollectionGroup] = []
        result.reserveCapacity(collections.count)
        for collection in collections {
            guard seen.insert(collection.id).inserted else { continue }
            var copy = collection
            copy.items = normalizeItems(collection.items, seen: &seen)
            result.append(copy)
        }
        return result
    }

    /// 树去重：`seen` 里已有的 id 丢掉（分组连整棵子树一起丢），没见过的收进来再递归。
    /// `seen` 在整棵树（或整个项目）范围共享，所以跨集合调用也能保证全局唯一。
    private static func normalizeItems(_ items: [CollectionItem], seen: inout Set<UUID>) -> [CollectionItem] {
        var result: [CollectionItem] = []
        result.reserveCapacity(items.count)
        for item in items {
            switch item {
            case .request(let request):
                guard seen.insert(request.id).inserted else { continue }
                result.append(.request(request))
            case .group(let group):
                guard seen.insert(group.id).inserted else { continue }
                var copy = group
                copy.items = normalizeItems(group.items, seen: &seen)
                result.append(.group(copy))
            }
        }
        return result
    }

    // MARK: - 重新发号（导入撞 id 时用）

    /// 给整棵树重新发一套新 id（集合自身、全部分组、全部请求），其余字段原样保留。
    /// 导入（Postman / Insomnia 的稳定派生 id）第二次导入同一文件时，靠这个避免和新集合撞 id。
    public func reidentified() -> CollectionGroup {
        var generator = SystemUUIDGenerator()
        return reidentified(using: &generator)
    }

    /// 同上，但 id 来源可注入（测试用确定性生成器）。
    public func reidentified<G: TreeIDGenerator>(using generator: inout G) -> CollectionGroup {
        func rebuild(_ items: [CollectionItem]) -> [CollectionItem] {
            items.map { item in
                switch item {
                case .request(var request):
                    request.id = generator.nextID()
                    return .request(request)
                case .group(let group):
                    var copy = group
                    copy.id = generator.nextID()
                    copy.items = rebuild(group.items)
                    return .group(copy)
                }
            }
        }
        var copy = self
        copy.id = generator.nextID()
        copy.items = rebuild(items)
        return copy
    }

    // MARK: - 分组路径

    /// 某个分组（不含集合自身）从顶层到它的名字路径（含它自己）；找不到返回 nil。
    public func pathOfGroup(id: UUID) -> [String]? {
        for item in items {
            guard case .group(let group) = item else { continue }
            if group.id == id { return [group.name] }
            if let below = group.pathOfGroup(id: id) {
                return [group.name] + below
            }
        }
        return nil
    }
}

/// 重新发号用的 id 生成器。
public protocol TreeIDGenerator {
    mutating func nextID() -> UUID
}

/// 系统随机 UUID（默认）。
public struct SystemUUIDGenerator: TreeIDGenerator {
    public init() {}
    public mutating func nextID() -> UUID { UUID() }
}
