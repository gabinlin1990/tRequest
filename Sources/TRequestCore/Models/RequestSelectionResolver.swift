import Foundation

/// 侧栏多选时推算「主选中项」（编辑器里显示、Return 改名作用的那一条）。
///
/// SwiftUI 的 `List(selection: Set<UUID>)` 只回传集合，不告诉我们最后点的是哪一行；
/// 这里按 mac 列表（Finder / Xcode 导航器）的习惯从集合变化里反推：
/// - 选区为空 → nil；
/// - 只新增一项（单击换选 / ⌘-click 加选）→ 新增的那项成为主项；
/// - Shift 连选一次新增多项 → 从旧主项出发，取新增里离它最远的那项（也就是鼠标点的那一端）；
/// - 只取消、没有新增 → 旧主项还在就保持，否则取侧栏顺序里第一个仍在选区里的。
public enum RequestSelectionResolver {
    public static func resolvePrimary(
        oldSelection: Set<UUID>,
        newSelection: Set<UUID>,
        oldPrimary: UUID?,
        orderedIDs: [UUID]
    ) -> UUID? {
        guard !newSelection.isEmpty else { return nil }

        // 选区没变：主项还在就保持。
        if newSelection == oldSelection {
            if let oldPrimary, newSelection.contains(oldPrimary) { return oldPrimary }
        }

        let added = newSelection.subtracting(oldSelection)
        if added.isEmpty {
            if let oldPrimary, newSelection.contains(oldPrimary) { return oldPrimary }
            return orderedIDs.first(where: { newSelection.contains($0) })
                ?? newSelection.min { $0.uuidString < $1.uuidString }
        }
        if added.count == 1 {
            return added.first
        }

        // 一次新增多项（Shift 连选 / ⌘A）。
        var indexByID: [UUID: Int] = [:]
        for (index, id) in orderedIDs.enumerated() where indexByID[id] == nil {
            indexByID[id] = index
        }
        let addedOrdered = added
            .compactMap { id in indexByID[id].map { (id: id, index: $0) } }
            .sorted { $0.index < $1.index }
        if let oldPrimary, let anchor = indexByID[oldPrimary], !addedOrdered.isEmpty {
            // 离旧主项最远的那一端 = 用户 Shift-click 的那一行。
            let far = addedOrdered.max { abs($0.index - anchor) < abs($1.index - anchor) }
            if let far { return far.id }
        }
        return addedOrdered.first?.id
            ?? orderedIDs.first(where: { newSelection.contains($0) })
            ?? newSelection.min { $0.uuidString < $1.uuidString }
    }
}
