import Foundation
import TRequestCore

/// 「移动到分组 ▸」嵌套菜单里的一个分组节点：子分组是它的 `children`（渲染成子 Menu）。
/// 纯数据结构，单测在 `GroupMoveMenuTests` / `SidebarTreeTests`。
struct GroupMoveMenuItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let children: [GroupMoveMenuItem]

    /// 有子分组时这一项渲染成 `Menu`（里面第一项是「移入本分组」，后面跟子分组子菜单）；
    /// 没有子分组时直接渲染成 `Button`。
    var hasChildren: Bool { !children.isEmpty }
}

/// 把集合的分组树转成「移动到分组」嵌套菜单的数据模型（顺序与侧栏树一致，请求节点不出现）。
enum GroupMoveMenu {
    /// 集合里的全部分组（按树顺序，嵌套保留）。集合为空 / nil → 空数组。
    static func items(in collection: CollectionGroup?) -> [GroupMoveMenuItem] {
        guard let collection else { return [] }
        return groupNodes(in: collection.items)
    }

    /// 从树的一层 items 里挑出分组节点递归成菜单树（请求节点跳过，顺序与树一致）。
    private static func groupNodes(in items: [CollectionItem]) -> [GroupMoveMenuItem] {
        var result: [GroupMoveMenuItem] = []
        for item in items {
            guard case .group(let group) = item else { continue }
            result.append(GroupMoveMenuItem(
                id: group.id,
                name: group.name,
                children: groupNodes(in: group.items)
            ))
        }
        return result
    }

    /// 菜单里能选的分组总数（含嵌套子分组）。
    static func count(in items: [GroupMoveMenuItem]) -> Int {
        items.reduce(0) { $0 + 1 + count(in: $1.children) }
    }
}
