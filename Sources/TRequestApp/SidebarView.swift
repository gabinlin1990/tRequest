import SwiftUI
import UniformTypeIdentifiers
import TRequestCore

/// 侧栏拖拽载荷：一次可拖多个请求 id（多选后整组一起拖）。
struct RequestDragPayload: Codable, Transferable {
    var ids: [UUID]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .data)
    }
}

/// 侧栏：集合（可折叠）+ 嵌套分组 + 请求列表。
/// 支持多选（⌘-click / Shift-click / ⌘A / 方向键）、多选感知右键菜单（分组 / 移动 / 复制 / 删除）、
/// 双击或 Return 行内改名、多选拖拽（排序 / 拖进分组 / 拖到集合）。
struct SidebarView: View {
    @EnvironmentObject private var model: AppModel

    @State private var searchText = ""
    /// 行内改名的草稿文本（正在改的那个条目）。
    @State private var renameDraft = ""
    /// 拖拽悬停的目标（请求行 / 分组头 / 集合头）id，用来画落点高亮。
    @State private var dropTargetID: UUID?

    var body: some View {
        List(selection: $model.selectedRequestIDs) {
            ForEach(filteredSections) { section in
                Section(isExpanded: expansion(for: section.id)) {
                    nodeRows(section.nodes, collectionID: section.id)
                } header: {
                    sectionHeader(section)
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $searchText, placement: .sidebar, prompt: "搜索请求")
        .onKeyPress(.return) {
            // 选中一行后按 Return 进入行内改名（只在单选、且没在改名时）
            guard model.editingSidebarID == nil,
                  model.selectedRequestIDs.count == 1,
                  let primary = model.primaryRequestID,
                  let name = model.sidebarItemName(for: primary) else { return .ignored }
            beginRename(id: primary, currentName: name)
            return .handled
        }
    }

    // MARK: - 过滤与折叠

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var filteredSections: [SidebarSection] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !keyword.isEmpty else { return model.sidebarSections }
        return model.sidebarSections.compactMap { section in
            guard let nodes = Self.filterNodes(section.nodes, keyword: keyword) else { return nil }
            return SidebarSection(
                id: section.id,
                title: section.title,
                requests: Self.flattenRequests(nodes),
                nodes: nodes
            )
        }
    }

    private static func matches(_ request: SidebarRequest, keyword: String) -> Bool {
        request.name.lowercased().contains(keyword)
            || request.method.displayName.lowercased().contains(keyword)
            || request.path.joined(separator: " ").lowercased().contains(keyword)
    }

    private static func filterNodes(_ nodes: [SidebarNode], keyword: String) -> [SidebarNode]? {
        var result: [SidebarNode] = []
        for node in nodes {
            switch node {
            case .request(let request):
                if matches(request, keyword: keyword) {
                    result.append(node)
                }
            case .group(let group):
                if let children = filterNodes(group.children, keyword: keyword) {
                    result.append(.group(SidebarGroup(id: group.id, name: group.name, children: children)))
                }
            }
        }
        return result.isEmpty ? nil : result
    }

    private static func flattenRequests(_ nodes: [SidebarNode]) -> [SidebarRequest] {
        var result: [SidebarRequest] = []
        for node in nodes {
            switch node {
            case .request(let request):
                result.append(request)
            case .group(let group):
                result.append(contentsOf: flattenRequests(group.children))
            }
        }
        return result
    }

    /// 集合 / 分组的展开绑定；搜索时强制展开，避免命中项被折叠藏起来。
    private func expansion(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { isSearching || !model.collapsedCollectionIDs.contains(id) },
            set: { expanded in
                if expanded {
                    model.collapsedCollectionIDs.remove(id)
                } else {
                    model.collapsedCollectionIDs.insert(id)
                }
            }
        )
    }

    // MARK: - 列表内容

    /// 递归渲染树节点。递归函数没法用不透明的 `some View` 返回类型（类型会自引用），所以返回 AnyView；
    /// 侧栏节点数量很小，这点类型擦除开销可以忽略。
    private func nodeRows(_ nodes: [SidebarNode], collectionID: UUID) -> AnyView {
        AnyView(
            ForEach(nodes) { node in
                switch node {
                case .request(let request):
                    requestRow(request)
                case .group(let group):
                    Section(isExpanded: expansion(for: group.id)) {
                        nodeRows(group.children, collectionID: collectionID)
                    } header: {
                        groupHeader(group, collectionID: collectionID)
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func requestRow(_ request: SidebarRequest) -> some View {
        let isEditing = model.editingSidebarID == request.id
        let row = SidebarRow(
            request: request,
            editingText: isEditing ? $renameDraft : nil,
            onCommitRename: { text in commitRename(id: request.id, to: text) },
            onCancelRename: { cancelRename() }
        )
        .tag(request.id)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            guard model.editingSidebarID != request.id else { return }
            beginRename(id: request.id, currentName: request.name)
        }
        .contextMenu { rowMenu(for: request) }

        if isEditing {
            // 改名时不挂 draggable / dropDestination，免得和文本框里拖选文字打架
            row
        } else {
            row
                .draggable(dragPayload(for: request))
                .dropDestination(for: RequestDragPayload.self) { payloads, _ in
                    dropBefore(payloads, targetID: request.id)
                } isTargeted: { targeted in
                    updateDropTarget(request.id, targeted: targeted)
                }
                .background(dropHighlight(request.id))
        }
    }

    // MARK: - 集合 / 分组标题

    private func sectionHeader(_ section: SidebarSection) -> some View {
        HStack(spacing: 6) {
            if model.editingSidebarID == section.id {
                InlineTextField(
                    text: $renameDraft,
                    fontSize: 12,
                    fontWeight: .semibold,
                    onCommit: { commitRename(id: section.id, to: $0) },
                    onCancel: { cancelRename() }
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(section.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        beginRename(id: section.id, currentName: section.title)
                    }
                Spacer(minLength: 4)
                Text("\(section.requests.count)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .contextMenu {
            Button("重命名") {
                beginRename(id: section.id, currentName: section.title)
            }
            Button("在 Finder 中显示集合文件") {
                model.revealInFinder(collectionID: section.id)
            }
            Button(model.collapsedCollectionIDs.contains(section.id) ? "展开" : "折叠") {
                let expanded = expansion(for: section.id)
                expanded.wrappedValue.toggle()
            }
        }
        .dropDestination(for: RequestDragPayload.self) { payloads, _ in
            dropIntoCollection(payloads, collectionID: section.id)
        } isTargeted: { targeted in
            updateDropTarget(section.id, targeted: targeted)
        }
        .background(dropHighlight(section.id))
    }

    private func groupHeader(_ group: SidebarGroup, collectionID: UUID) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .font(.caption)
                .foregroundStyle(.secondary)
            if model.editingSidebarID == group.id {
                InlineTextField(
                    text: $renameDraft,
                    fontSize: 12,
                    fontWeight: .medium,
                    onCommit: { commitRename(id: group.id, to: $0) },
                    onCancel: { cancelRename() }
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(group.name)
                    .font(.subheadline)
                    .lineLimit(1)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        beginRename(id: group.id, currentName: group.name)
                    }
                Spacer(minLength: 4)
            }
        }
        .contextMenu {
            Button("重命名") {
                beginRename(id: group.id, currentName: group.name)
            }
        }
        .dropDestination(for: RequestDragPayload.self) { payloads, _ in
            dropIntoGroup(payloads, groupID: group.id, collectionID: collectionID)
        } isTargeted: { targeted in
            updateDropTarget(group.id, targeted: targeted)
        }
        .background(dropHighlight(group.id))
    }

    // MARK: - 行内改名

    private func beginRename(id: UUID, currentName: String) {
        renameDraft = currentName
        model.editingSidebarID = id
    }

    private func commitRename(id: UUID, to text: String) {
        model.editingSidebarID = nil
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // 空名：直接结束编辑，保留原名
        guard !trimmed.isEmpty else { return }
        model.commitSidebarRename(id: id, to: trimmed)
    }

    private func cancelRename() {
        model.editingSidebarID = nil
    }

    // MARK: - 行内右键菜单（多选感知）

    /// 右键作用的目标：点在已选中的行上 → 整个选择集；点在未选中的行上 → 只有这一行。
    private func contextTargets(for request: SidebarRequest) -> Set<UUID> {
        model.selectedRequestIDs.contains(request.id) ? model.selectedRequestIDs : [request.id]
    }

    /// 「移动到分组 ▸」列哪个集合的分组：主项所在集合优先，否则第一条目标所在集合。
    private func targetCollectionID(for targets: Set<UUID>) -> UUID? {
        let ordered = model.sidebarSections.flatMap { $0.requests.map(\.id) }.filter { targets.contains($0) }
        if let primary = model.primaryRequestID, targets.contains(primary),
           let collection = model.collectionID(containing: primary) {
            return collection
        }
        if let first = ordered.first {
            return model.collectionID(containing: first)
        }
        return nil
    }

    @ViewBuilder
    private func rowMenu(for request: SidebarRequest) -> some View {
        let selection = model.selectedRequestIDs
        let targets = contextTargets(for: request)
        let isMulti = targets.count > 1

        if isMulti {
            Text("已选 \(targets.count) 项")
            Divider()
        }

        Button(isMulti ? "新建分组…（包含所选 \(targets.count) 项）" : "新建分组…") {
            createGroup(targets: targets)
        }

        Menu("移动到分组") {
            if let collectionID = targetCollectionID(for: targets) {
                let paths = model.groupPaths(inCollection: collectionID)
                ForEach(paths) { path in
                    Button(path.title) {
                        model.moveRequests(ids: targets, intoGroup: path.id, inCollection: collectionID)
                    }
                }
                if !paths.isEmpty { Divider() }
                Button("移出分组") {
                    model.ungroupRequests(ids: targets)
                }
                .disabled(!model.hasGroupedSelection(targets))
            }
        }

        Button("制作副本") {
            model.duplicateRequests(ids: targets)
        }

        if !isMulti {
            Button("重命名") {
                if !selection.contains(request.id) {
                    model.selectOnly(request.id)
                }
                beginRename(id: request.id, currentName: request.name)
            }
            Button("复制为 cURL") {
                model.copyRequestAsCurl(id: request.id)
            }
        }

        Divider()

        if !isMulti {
            Button("在 Finder 中显示") {
                if !selection.contains(request.id) {
                    model.selectOnly(request.id)
                }
                model.revealInFinder(requestID: request.id)
            }
            Divider()
        }

        Button(isMulti ? "删除 \(targets.count) 项" : "删除", role: .destructive) {
            // 右键未选中的行：先按 mac 惯例把选择切到该行，再删（选区落到相邻请求上）
            if !selection.contains(request.id) {
                model.selectOnly(request.id)
            }
            model.deleteRequests(ids: targets)
        }
    }

    private func createGroup(targets: Set<UUID>) {
        guard let groupID = model.groupRequests(ids: targets) else { return }
        // 建完立刻进入行内改名（名字已全选，直接打字就能换名）
        let name = model.currentGroupName(for: groupID) ?? CollectionGroup.defaultGroupName
        beginRename(id: groupID, currentName: name)
    }

    // MARK: - 拖拽

    private func dragPayload(for request: SidebarRequest) -> RequestDragPayload {
        // 拖已选中的行 = 整组一起拖；拖未选中的行 = 只拖这一行
        if model.selectedRequestIDs.contains(request.id), model.selectedRequestIDs.count > 1 {
            return RequestDragPayload(ids: model.selectedRequests.map(\.id))
        }
        return RequestDragPayload(ids: [request.id])
    }

    private func dropBefore(_ payloads: [RequestDragPayload], targetID: UUID) -> Bool {
        let ids = Set(payloads.flatMap(\.ids))
        return model.moveRequests(ids: ids, before: targetID)
    }

    private func dropIntoGroup(_ payloads: [RequestDragPayload], groupID: UUID, collectionID: UUID) -> Bool {
        let ids = Set(payloads.flatMap(\.ids))
        return model.moveRequests(ids: ids, intoGroup: groupID, inCollection: collectionID)
    }

    private func dropIntoCollection(_ payloads: [RequestDragPayload], collectionID: UUID) -> Bool {
        let ids = Set(payloads.flatMap(\.ids))
        return model.moveRequests(ids: ids, intoGroup: nil, inCollection: collectionID)
    }

    private func updateDropTarget(_ id: UUID, targeted: Bool) {
        if targeted {
            dropTargetID = id
        } else if dropTargetID == id {
            dropTargetID = nil
        }
    }

    @ViewBuilder
    private func dropHighlight(_ id: UUID) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(dropTargetID == id ? Color.accentColor.opacity(0.18) : Color.clear)
    }
}

/// 侧栏一行：方法色块 + 请求名（改名时换成行内文本框）。
struct SidebarRow: View {
    let request: SidebarRequest
    var editingText: Binding<String>? = nil
    var onCommitRename: (String) -> Void = { _ in }
    var onCancelRename: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Text(request.method.displayName)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(request.method.uiTint)
                .frame(width: 46, alignment: .leading)
            if let editingText {
                InlineTextField(
                    text: editingText,
                    fontSize: 13,
                    onCommit: onCommitRename,
                    onCancel: onCancelRename
                )
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text(request.name)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }
}
