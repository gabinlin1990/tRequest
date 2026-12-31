import Foundation
import CoreGraphics
import TRequestCore

/// 侧栏列表里的**一行**（集合标题 / 分组 / 请求），带层级深度。
///
/// 为什么不再用 SwiftUI 嵌套 `Section`：分组可以任意嵌套，嵌套 Section 的缩进、展开 / 折叠、
/// 拖放落点和行框都不受控；这里按「展开状态」把整棵树拍平成有序的扁平行列表，缩进、折叠、
/// 计数全是纯逻辑（`SidebarListRowBuilder`，可单测），`List` 只负责渲染一列行。
struct SidebarListRow: Identifiable, Equatable {
    enum Kind: Equatable {
        /// 集合标题行。
        case collection(id: UUID, title: String, requestCount: Int)
        /// 分组行：`requestCount` 是分组里（含子分组）的请求总数，`subgroupCount` 是直属子分组数。
        case group(
            id: UUID,
            name: String,
            collectionID: UUID,
            requestCount: Int,
            subgroupCount: Int,
            isExpanded: Bool
        )
        /// 请求行。
        case request(SidebarRequest, collectionID: UUID)
    }

    let id: UUID
    /// 层级：集合标题 = 0，集合顶层请求 / 分组 = 1，子分组 = 2 …
    let depth: Int
    let kind: Kind
}

/// 侧栏扁平行列表的纯逻辑构建（`SidebarView` 的 `List` 直接 `ForEach` 它）。
enum SidebarListRowBuilder {
    /// 每深一层多缩进的宽度（pt）；depth 0 / 1 不额外缩进，depth 2 起每层 +14。
    static let indentStep: CGFloat = 14

    /// 某层级的内容缩进（pt）。
    static func indent(forDepth depth: Int) -> CGFloat {
        depth <= 1 ? 0 : CGFloat(depth - 1) * indentStep
    }

    /// 按展开状态把集合树拍平成行列表：
    /// - 每个集合先出一行集合标题（depth 0）；
    /// - 集合折叠且不在搜索时，跳过它的所有子行；
    /// - 分组的子行同理（分组折叠只保留分组行本身，计数仍在）；
    /// - 搜索时一律展开（命中项不能被折叠藏起来）。
    static func rows(
        sections: [SidebarSection],
        collapsed: Set<UUID>,
        isSearching: Bool
    ) -> [SidebarListRow] {
        var result: [SidebarListRow] = []
        for section in sections {
            result.append(SidebarListRow(
                id: section.id,
                depth: 0,
                kind: .collection(id: section.id, title: section.title, requestCount: section.requests.count)
            ))
            let expanded = isSearching || !collapsed.contains(section.id)
            guard expanded else { continue }
            append(
                section.nodes,
                collectionID: section.id,
                depth: 1,
                collapsed: collapsed,
                isSearching: isSearching,
                into: &result
            )
        }
        return result
    }

    private static func append(
        _ nodes: [SidebarNode],
        collectionID: UUID,
        depth: Int,
        collapsed: Set<UUID>,
        isSearching: Bool,
        into result: inout [SidebarListRow]
    ) {
        for node in nodes {
            switch node {
            case .request(let request):
                result.append(SidebarListRow(
                    id: request.id,
                    depth: depth,
                    kind: .request(request, collectionID: collectionID)
                ))
            case .group(let group):
                let expanded = isSearching || !collapsed.contains(group.id)
                result.append(SidebarListRow(
                    id: group.id,
                    depth: depth,
                    kind: .group(
                        id: group.id,
                        name: group.name,
                        collectionID: collectionID,
                        requestCount: totalRequests(in: group.children),
                        subgroupCount: subgroupCount(in: group.children),
                        isExpanded: expanded
                    )
                ))
                guard expanded else { continue }
                append(
                    group.children,
                    collectionID: collectionID,
                    depth: depth + 1,
                    collapsed: collapsed,
                    isSearching: isSearching,
                    into: &result
                )
            }
        }
    }

    /// 节点子树里的请求总数（含任意深度的子分组）。
    static func totalRequests(in nodes: [SidebarNode]) -> Int {
        var count = 0
        for node in nodes {
            switch node {
            case .request: count += 1
            case .group(let group): count += totalRequests(in: group.children)
            }
        }
        return count
    }

    /// 咱们的直接子分组数（不含更深层）。
    static func subgroupCount(in nodes: [SidebarNode]) -> Int {
        nodes.reduce(0) { partial, node in
            if case .group = node { return partial + 1 }
            return partial
        }
    }
}
