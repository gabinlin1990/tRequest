import Foundation

/// 分组路径：集合里某个分组的定位（给「移动到分组 ▸」菜单用）。
public struct GroupPath: Identifiable, Hashable, Sendable {
    /// 分组 id。
    public let id: UUID
    /// 从集合根到该分组的名字路径（不含集合名）。
    public let names: [String]

    public init(id: UUID, names: [String]) {
        self.id = id
        self.names = names
    }

    /// 菜单标题：「子分组 / 更深的分组」。
    public var title: String { names.joined(separator: " / ") }
}

// MARK: - 集合树的结构编辑（分组 / 移动 / 移出分组 / 改名）

extension CollectionGroup {
    /// 名字为空时回退用的默认分组名。
    public static let defaultGroupName = "新建分组"

    // MARK: 查找

    /// 深度优先查找请求（第一个匹配）。
    public func request(withID id: UUID) -> APIRequest? {
        for item in items {
            switch item {
            case .request(let request):
                if request.id == id { return request }
            case .group(let group):
                if let found = group.request(withID: id) { return found }
            }
        }
        return nil
    }

    /// 查找树里的**子分组**（不含集合自身）。
    public func group(withID id: UUID) -> CollectionGroup? {
        for item in items {
            if case .group(let group) = item {
                if group.id == id { return group }
                if let found = group.group(withID: id) { return found }
            }
        }
        return nil
    }

    /// 请求所在的分组路径（名字数组）：顶层请求为空数组，不在树里返回 nil。
    public func pathOfRequest(id: UUID) -> [String]? {
        for item in items {
            switch item {
            case .request(let request):
                if request.id == id { return [] }
            case .group(let group):
                if let below = group.pathOfRequest(id: id) {
                    return [group.name] + below
                }
            }
        }
        return nil
    }

    /// 就地改写匹配的子分组（不含集合自身）的三个默认值字段：变量 / 默认请求头 / 默认认证。
    /// nil / 空数组 / `.none` 归一成 nil（编码不写键）；返回是否命中。
    @discardableResult
    public mutating func updateGroupSettings(
        id: UUID,
        variables: [KeyValueItem]?,
        headers: [KeyValueItem]?,
        auth: APIAuthRef?
    ) -> Bool {
        for index in items.indices {
            guard case .group(var group) = items[index] else { continue }
            if group.id == id {
                group.variables = (variables?.isEmpty ?? true) ? nil : variables
                group.headers = (headers?.isEmpty ?? true) ? nil : headers
                group.auth = (auth?.isNone ?? true) ? nil : auth
                items[index] = .group(group)
                return true
            }
            if group.updateGroupSettings(id: id, variables: variables, headers: headers, auth: auth) {
                items[index] = .group(group)
                return true
            }
        }
        return false
    }

    /// 列出所有子分组（深度优先，带名字路径），给菜单用。
    public func groupPaths() -> [GroupPath] {
        var result: [GroupPath] = []
        func collect(_ items: [CollectionItem], path: [String]) {
            for item in items {
                if case .group(let group) = item {
                    let names = path + [group.name]
                    result.append(GroupPath(id: group.id, names: names))
                    collect(group.items, path: names)
                }
            }
        }
        collect(items, path: [])
        return result
    }

    // MARK: 增删

    /// 从树里移除匹配的请求，返回被移除的请求（深度优先第一个）；没找到返回 nil。
    ///
    /// 单父树不变量：同一 id 的**所有**出现都会被移除（历史遗留 / 损坏的重复副本顺手清掉，
    /// 不会因为只删第一个而留下一份"幽灵"）。
    @discardableResult
    public mutating func removeRequest(id: UUID) -> APIRequest? {
        var first: APIRequest?
        removeAllRequests(id: id, first: &first)
        return first
    }

    /// 递归移除全部匹配（保留深度优先第一个到 `first`）。
    private mutating func removeAllRequests(id: UUID, first: inout APIRequest?) {
        var index = 0
        while index < items.count {
            switch items[index] {
            case .request(let request):
                if request.id == id {
                    if first == nil { first = request }
                    items.remove(at: index)
                } else {
                    index += 1
                }
            case .group(var group):
                group.removeAllRequests(id: id, first: &first)
                items[index] = .group(group)
                index += 1
            }
        }
    }

    /// 从树里移除匹配的子分组（连同它下面的请求与嵌套子分组一起整棵摘掉）；返回被移除的分组，没找到返回 nil。
    /// 只匹配子分组（不含集合自身）——删集合由 App 层走集合数组 + `ProjectStore.delete(collectionID:)`。
    @discardableResult
    public mutating func removeGroup(id: UUID) -> CollectionGroup? {
        var first: CollectionGroup?
        removeAllGroups(id: id, first: &first)
        return first
    }

    /// 递归移除全部同 id 的分组（单父树：重复副本一起清掉，返回深度优先第一个）。
    private mutating func removeAllGroups(id: UUID, first: inout CollectionGroup?) {
        var index = 0
        while index < items.count {
            guard case .group(var group) = items[index] else {
                index += 1
                continue
            }
            if group.id == id {
                if first == nil { first = group }
                items.remove(at: index)
                continue
            }
            group.removeAllGroups(id: id, first: &first)
            items[index] = .group(group)
            index += 1
        }
    }

    /// 把请求插到目标请求前面（支持嵌套分组里）。
    ///
    /// 单父树不变量：`request.id` 已在树里时先移除旧位置（移动语义），不会插出第二份；
    /// 目标请求不存在、或目标是它自己 → 不改树返回 false。
    @discardableResult
    public mutating func insertRequest(_ request: APIRequest, before targetID: UUID) -> Bool {
        guard request.id != targetID, self.request(withID: targetID) != nil else { return false }
        removeRequest(id: request.id)
        return insertRequestRaw(request, before: targetID)
    }

    /// 把请求插到目标请求后面（支持嵌套分组里）。单父规则同 `insertRequest(_:before:)`。
    @discardableResult
    public mutating func insertRequest(_ request: APIRequest, after targetID: UUID) -> Bool {
        guard request.id != targetID, self.request(withID: targetID) != nil else { return false }
        removeRequest(id: request.id)
        return insertRequestRaw(request, after: targetID)
    }

    private mutating func insertRequestRaw(_ request: APIRequest, before targetID: UUID) -> Bool {
        for index in items.indices {
            switch items[index] {
            case .request(let existing):
                if existing.id == targetID {
                    items.insert(.request(request), at: index)
                    return true
                }
            case .group(var group):
                if group.insertRequestRaw(request, before: targetID) {
                    items[index] = .group(group)
                    return true
                }
            }
        }
        return false
    }

    private mutating func insertRequestRaw(_ request: APIRequest, after targetID: UUID) -> Bool {
        for index in items.indices {
            switch items[index] {
            case .request(let existing):
                if existing.id == targetID {
                    items.insert(.request(request), at: index + 1)
                    return true
                }
            case .group(var group):
                if group.insertRequestRaw(request, after: targetID) {
                    items[index] = .group(group)
                    return true
                }
            }
        }
        return false
    }

    /// 把请求追加到指定分组末尾；`groupID == nil` 表示集合顶层末尾。分组不存在返回 false。
    ///
    /// 单父树不变量：`request.id` 已在树里时先移除旧位置（移动语义），同一请求永远只留一份。
    @discardableResult
    public mutating func appendRequest(_ request: APIRequest, toGroup groupID: UUID?) -> Bool {
        if let groupID, group(withID: groupID) == nil { return false }
        removeRequest(id: request.id)
        guard let groupID else {
            items.append(.request(request))
            return true
        }
        return appendRequestRaw(request, toGroup: groupID)
    }

    private mutating func appendRequestRaw(_ request: APIRequest, toGroup groupID: UUID) -> Bool {
        for index in items.indices {
            guard case .group(var group) = items[index] else { continue }
            if group.id == groupID {
                group.items.append(.request(request))
                items[index] = .group(group)
                return true
            }
            if group.appendRequestRaw(request, toGroup: groupID) {
                items[index] = .group(group)
                return true
            }
        }
        return false
    }

    /// 在指定分组（`groupID == nil` 表示集合顶层）末尾追加一个子分组；目标分组不存在返回 false。
    /// 侧栏「新建分组 / 新建子分组」按钮用（空分组也能单独存在，和 Context 菜单里的「用所选请求建分组」不同）。
    @discardableResult
    public mutating func appendGroup(_ group: CollectionGroup, toGroup groupID: UUID?) -> Bool {
        // 单父树不变量：进来的分组先自己归一（去掉内部重复），且它的任何 id 都不能和现有树冲突
        //（撞 id 的分组一律拒绝，绝不把同一分组挂在两处；自环 / 嵌进自己子孙同理由 id 冲突挡住）。
        let incoming = group.normalized()
        guard incoming.id != id, treeIDs().isDisjoint(with: incoming.treeIDs()) else { return false }
        if let groupID, self.group(withID: groupID) == nil { return false }
        guard let groupID else {
            items.append(.group(incoming))
            return true
        }
        return appendGroupRaw(incoming, toGroup: groupID)
    }

    private mutating func appendGroupRaw(_ group: CollectionGroup, toGroup groupID: UUID) -> Bool {
        for index in items.indices {
            guard case .group(var existing) = items[index] else { continue }
            if existing.id == groupID {
                existing.items.append(.group(group))
                items[index] = .group(existing)
                return true
            }
            if existing.appendGroupRaw(group, toGroup: groupID) {
                items[index] = .group(existing)
                return true
            }
        }
        return false
    }

    // MARK: 分组操作

    /// 用树里选中的请求新建分组并包住它们。
    ///
    /// - 新分组插在「第一个选中请求」原来的位置（同一层）；组内按树里的先后顺序排列。
    /// - 选中的请求分散在不同层级时，都从原位置抽出来放进新分组；被抽空的旧分组保留。
    /// - 名字去首尾空白；空名回退为 `defaultGroupName`；和已有分组（或集合自己）重名时
    ///   自动追加「 2」「 3」…直到不重复。
    /// - 没有任何选中的请求返回 nil，树保持不变。
    @discardableResult
    public mutating func groupRequests(ids: Set<UUID>, name: String = CollectionGroup.defaultGroupName) -> CollectionGroup? {
        guard !ids.isEmpty else { return nil }

        // 按展开顺序收集命中（同一 id 只取第一次出现）。
        var seen = Set<UUID>()
        var ordered: [(parentPath: [UUID], index: Int, request: APIRequest)] = []
        func collect(_ items: [CollectionItem], parentPath: [UUID]) {
            for (index, item) in items.enumerated() {
                switch item {
                case .request(let request):
                    if ids.contains(request.id), seen.insert(request.id).inserted {
                        ordered.append((parentPath, index, request))
                    }
                case .group(let group):
                    collect(group.items, parentPath: parentPath + [group.id])
                }
            }
        }
        collect(items, parentPath: [])
        guard let first = ordered.first else { return nil }

        // 第一个命中在父层里的下标：它之前的项都没有被选中，所以移除后这个下标仍然就是原位置。
        let insertPath = first.parentPath
        let insertIndex = first.index

        for entry in ordered {
            removeRequest(id: entry.request.id)
        }

        let groupName = uniqueGroupName(base: name)
        let newGroup = CollectionGroup(name: groupName, items: ordered.map { .request($0.request) })
        insertGroup(newGroup, atPath: insertPath, index: insertIndex)
        return newGroup
    }

    /// 把树里的选中请求移动进某个分组（`groupID == nil` 表示移到集合顶层末尾）。
    /// 组内顺序按选中请求在树里的先后顺序。目标分组不存在或一个都没命中返回 false（树不变）。
    @discardableResult
    public mutating func move(requests ids: Set<UUID>, intoGroup groupID: UUID?) -> Bool {
        guard !ids.isEmpty else { return false }
        if let groupID, group(withID: groupID) == nil { return false }

        var seen = Set<UUID>()
        var ordered: [APIRequest] = []
        for entry in flattenedRequests() where ids.contains(entry.request.id) {
            if seen.insert(entry.request.id).inserted {
                ordered.append(entry.request)
            }
        }
        guard !ordered.isEmpty else { return false }

        for request in ordered {
            removeRequest(id: request.id)
        }
        for request in ordered {
            // 空分组保留不删，所以目标分组一直存在。
            _ = appendRequest(request, toGroup: groupID)
        }
        return true
    }

    /// 把选中的请求移出所在分组，回到「分组所在的层级」：只上移一层，不穿透多层。
    /// 已经在当前层顶层的请求不动；一个都没移动返回 false。
    @discardableResult
    public mutating func ungroup(ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty else { return false }
        var moved = false
        ungroupChildren(ids: ids, moved: &moved)
        return moved
    }

    /// 重命名集合自身或树里的某个分组：名字去空白，空名忽略，名字没变返回 false。
    @discardableResult
    public mutating func renameGroup(id: UUID, to newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if self.id == id {
            guard name != trimmed else { return false }
            name = trimmed
            return true
        }
        for index in items.indices {
            guard case .group(var group) = items[index] else { continue }
            if group.renameGroup(id: id, to: trimmed) {
                items[index] = .group(group)
                return true
            }
        }
        return false
    }

    // MARK: 内部工具

    /// 递归上移：本层每个分组的「原本直属的」命中请求移到本层；更深层的交给递归。
    private mutating func ungroupChildren(ids: Set<UUID>, moved: inout Bool) {
        var index = 0
        while index < items.count {
            guard case .group(var group) = items[index] else {
                index += 1
                continue
            }
            // 先按递归前的状态记下直属命中：递归上移进来的更深层请求不会在这里被二次上移。
            let directHits: [APIRequest] = group.items.compactMap { item in
                if case .request(let request) = item, ids.contains(request.id) { return request }
                return nil
            }
            group.ungroupChildren(ids: ids, moved: &moved)
            if !directHits.isEmpty {
                let hitIDs = Set(directHits.map(\.id))
                group.items.removeAll { item in
                    if case .request(let request) = item, hitIDs.contains(request.id) { return true }
                    return false
                }
                moved = true
            }
            items[index] = .group(group)
            if !directHits.isEmpty {
                items.insert(contentsOf: directHits.map { CollectionItem.request($0) }, at: index + 1)
                index += 1 + directHits.count
            } else {
                index += 1
            }
        }
    }

    /// 树里所有分组名（含集合自己的名字，避免分组和集合同名）。
    private func allGroupNamesIncludingSelf() -> Set<String> {
        var names: Set<String> = [name]
        func collect(_ items: [CollectionItem]) {
            for item in items {
                if case .group(let group) = item {
                    names.insert(group.name)
                    collect(group.items)
                }
            }
        }
        collect(items)
        return names
    }

    /// 给新分组起一个在整棵树里不重复的名字（集合名也算占用）：空名回退 `defaultGroupName`，
    /// 重名自动追加「 2」「 3」…。侧栏「新建分组」按钮先取名再用 `appendGroup` 写入时用。
    public func uniqueGroupName(base: String) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = trimmed.isEmpty ? CollectionGroup.defaultGroupName : trimmed
        let taken = allGroupNamesIncludingSelf()
        if !taken.contains(stem) { return stem }
        var suffix = 2
        while taken.contains("\(stem) \(suffix)") {
            suffix += 1
        }
        return "\(stem) \(suffix)"
    }

    private mutating func insertGroup(_ group: CollectionGroup, atPath path: [UUID], index: Int) {
        guard let head = path.first else {
            let clamped = min(max(index, 0), items.count)
            items.insert(.group(group), at: clamped)
            return
        }
        let rest = Array(path.dropFirst())
        for position in items.indices {
            guard case .group(var sub) = items[position], sub.id == head else { continue }
            sub.insertGroup(group, atPath: rest, index: index)
            items[position] = .group(sub)
            return
        }
        // 兜底：路径找不到（树在移除过程中变了）就放顶层末尾，别把新分组弄丢。
        items.append(.group(group))
    }
}
