import SwiftUI
import AppKit
import UniformTypeIdentifiers
import TRequestCore

/// 侧栏拖拽载荷：一次可拖多个请求 id（多选后整组一起拖）。
struct RequestDragPayload: Codable, Transferable {
    var ids: [UUID]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .data)
    }
}

/// 侧栏列表的命名坐标系（行框与旁路指针监听的坐标都以它为准）。
enum SidebarCoordinateSpace {
    static let name = "tRequest.sidebar.list"
}

/// 收集侧栏各行（请求 / 分组 / 集合标题）在列表坐标系里的位置，左右双击命中判断。
struct SidebarItemFramePreferenceKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] { [:] }

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// 侧栏指针旁路监听：只观察鼠标按下，不消费事件、不参与命中测试。
///
/// 为什么不用 SwiftUI 手势：在 `List(selection:)` 的行上挂 `.onTapGesture` /
/// `.simultaneousGesture` 会抢走整行的鼠标事件，导致原生单选 / ⌘多选 / Shift 连选全部失效。
/// 这里只在窗口事件流旁听并返回原事件，原生 List 选择完全不受影响。
struct SidebarPointerMonitor: NSViewRepresentable {
    let onPointerDown: (CGPoint, Int, NSEvent.ModifierFlags) -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onPointerDown = onPointerDown
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.onPointerDown = onPointerDown
    }

    final class MonitorView: NSView {
        var onPointerDown: ((CGPoint, Int, NSEvent.ModifierFlags) -> Void)?
        private var monitor: Any?

        override var isFlipped: Bool { true }

        /// 不参与命中测试：背景监听层不能挡住列表本身的点击 / 拖拽 / 右键。
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                let point = self.convert(event.locationInWindow, from: nil)
                self.onPointerDown?(point, event.clickCount, event.modifierFlags)
                return event
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { removeMonitor() }
            super.viewWillMove(toWindow: newWindow)
        }

        private func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

/// 旁路指针按下的处理结果（纯逻辑，单测在 `SidebarPointerTests`）。
enum SidebarPointerAction: Equatable {
    /// 不改动（例如请求行单击：交给原生 List 选择）。
    case none
    /// 进入行内改名（请求行 / 标题双击）。
    case rename(UUID)
    /// 切换集合 / 分组折叠（标题单击）。
    case toggleCollapse(UUID)
}

/// 侧栏行框命中与指针动作判定（纯逻辑，单测在 `SidebarPointerTests`）。
enum SidebarPointerResolver {
    /// 坐标落在哪个行框里；没有任何行框包含它返回 nil。
    static func hitTest(point: CGPoint, frames: [UUID: CGRect]) -> UUID? {
        frames
            .filter { $0.value.contains(point) }
            .min { $0.value.minY < $1.value.minY }?
            .key
    }

    static func action(
        point: CGPoint,
        clickCount: Int,
        modifiers: NSEvent.ModifierFlags,
        frames: [UUID: CGRect],
        isRequest: (UUID) -> Bool,
        isSearching: Bool
    ) -> SidebarPointerAction {
        guard let id = hitTest(point: point, frames: frames) else { return .none }
        if isRequest(id) {
            // 请求行：单击一律交给 List 原生选择（单选 / ⌘ / Shift / 方向键）；只有双击改名
            return clickCount == 2 ? .rename(id) : .none
        }
        if clickCount >= 2 { return .rename(id) }
        guard clickCount == 1,
              !modifiers.contains(.command),
              !modifiers.contains(.shift),
              !isSearching else { return .none }
        return .toggleCollapse(id)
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
    /// 各行（请求 / 分组 / 集合标题）在列表坐标系里的位置（双击命中 / 标题单击折叠用）。
    @State private var itemFrames: [UUID: CGRect] = [:]
    /// 集合 / 分组标题的单击折叠任务：等过双击间隔再切，双击时取消去改名。
    @State private var headerClickTask: Task<Void, Never>?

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
        .coordinateSpace(name: SidebarCoordinateSpace.name)
        .onPreferenceChange(SidebarItemFramePreferenceKey.self) { frames in
            itemFrames = frames
        }
        .background(
            SidebarPointerMonitor { point, clickCount, modifiers in
                handleSidebarPointer(at: point, clickCount: clickCount, modifiers: modifiers)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        )
        .searchable(text: $searchText, placement: .sidebar, prompt: L10n.t("搜索请求", "Search Requests"))
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // 侧栏底部 Git 状态条（当前分支 + 改动数 / 冲突数，点开 Git 面板）；没有项目 / 非 Git 仓库时不显示。
            if model.projectURL != nil && model.gitEnabled {
                VStack(spacing: 0) {
                    Hairline()
                    SidebarGitBar()
                }
                .background(.bar)
            }
        }
        .onDisappear {
            headerClickTask?.cancel()
            headerClickTask = nil
        }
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
        .contextMenu { rowMenu(for: request) }

        if isEditing {
            // 改名时不挂 draggable / dropDestination，免得和文本框里拖选文字打架
            row
                .background(frameReader(request.id))
        } else {
            row
                .draggable(dragPayload(for: request))
                .dropDestination(for: RequestDragPayload.self) { payloads, _ in
                    dropBefore(payloads, targetID: request.id)
                } isTargeted: { targeted in
                    updateDropTarget(request.id, targeted: targeted)
                }
                .background(dropHighlight(request.id))
                .background(frameReader(request.id))
        }
    }

    /// 把一行（或标题）在列表坐标系里的位置记录到 preference（不参与命中测试）。
    private func frameReader(_ id: UUID) -> some View {
        GeometryReader { proxy in
            Color.clear.preference(
                key: SidebarItemFramePreferenceKey.self,
                value: [id: proxy.frame(in: .named(SidebarCoordinateSpace.name))]
            )
        }
        .allowsHitTesting(false)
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
                Spacer(minLength: 4)
                Text("\(section.requests.count)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .contextMenu {
            Button(L10n.t("重命名", "Rename")) {
                beginRename(id: section.id, currentName: section.title)
            }
            Button(L10n.t("集合设置…", "Collection Settings…")) {
                ScopeSettingsWindow.showCollection(model: model, collectionID: section.id)
            }
            Button(L10n.t("运行集合…", "Run Collection…")) {
                RunnerWindow.show(model: model, collectionID: section.id)
            }
            Button(L10n.t("在 Finder 中显示集合文件", "Reveal Collection File in Finder")) {
                model.revealInFinder(collectionID: section.id)
            }
            Button(L10n.t("导出为 OpenAPI…", "Export as OpenAPI…")) {
                model.beginOpenAPIExport(scopeCollectionID: section.id)
            }
            Button(model.collapsedCollectionIDs.contains(section.id)
                ? L10n.t("展开", "Expand")
                : L10n.t("折叠", "Collapse")) {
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
        .background(frameReader(section.id))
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
                Spacer(minLength: 4)
            }
        }
        .contextMenu {
            Button(L10n.t("重命名", "Rename")) {
                beginRename(id: group.id, currentName: group.name)
            }
            Button(L10n.t("分组设置…", "Group Settings…")) {
                ScopeSettingsWindow.showGroup(model: model, collectionID: collectionID, groupID: group.id)
            }
        }
        .dropDestination(for: RequestDragPayload.self) { payloads, _ in
            dropIntoGroup(payloads, groupID: group.id, collectionID: collectionID)
        } isTargeted: { targeted in
            updateDropTarget(group.id, targeted: targeted)
        }
        .background(dropHighlight(group.id))
        .background(frameReader(group.id))
    }

    // MARK: - 旁路指针：双击改名 / 标题单击折叠

    /// 旁路监听收到的鼠标按下（坐标在侧栏列表坐标系里）。
    private func handleSidebarPointer(at point: CGPoint, clickCount: Int, modifiers: NSEvent.ModifierFlags) {
        guard model.editingSidebarID == nil else { return }
        let action = SidebarPointerResolver.action(
            point: point,
            clickCount: clickCount,
            modifiers: modifiers,
            frames: itemFrames,
            isRequest: { model.sidebarItemIsRequest(id: $0) },
            isSearching: isSearching
        )
        switch action {
        case .none:
            break
        case .rename(let id):
            guard let name = model.sidebarItemName(for: id) else { return }
            headerClickTask?.cancel()
            headerClickTask = nil
            beginRename(id: id, currentName: name)
        case .toggleCollapse(let id):
            scheduleHeaderCollapseToggle(id: id)
        }
    }

    /// 标题单击折叠：等 0.25 秒确认不是双击；如果点击本身已经被原生折叠箭头处理过
    /// （`collapsedCollectionIDs` 已经变了），就不再重复切换。
    private func scheduleHeaderCollapseToggle(id: UUID) {
        headerClickTask?.cancel()
        let wasCollapsed = model.collapsedCollectionIDs.contains(id)
        let model = self.model
        headerClickTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if model.collapsedCollectionIDs.contains(id) == wasCollapsed {
                model.toggleSidebarCollapsed(id: id)
            }
        }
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
            Text(L10n.t("已选 \(targets.count) 项", "\(targets.count) selected"))
            Divider()
        }

        Button(isMulti
            ? L10n.t("新建分组…（包含所选 \(targets.count) 项）", "New Group… (with \(targets.count) selected)")
            : L10n.t("新建分组…", "New Group…")) {
            createGroup(targets: targets)
        }

        Menu(L10n.t("移动到分组", "Move to Group")) {
            if let collectionID = targetCollectionID(for: targets) {
                let paths = model.groupPaths(inCollection: collectionID)
                ForEach(paths) { path in
                    Button(path.title) {
                        model.moveRequests(ids: targets, intoGroup: path.id, inCollection: collectionID)
                    }
                }
                if !paths.isEmpty { Divider() }
                Button(L10n.t("移出分组", "Remove from Group")) {
                    model.ungroupRequests(ids: targets)
                }
                .disabled(!model.hasGroupedSelection(targets))
            }
        }

        Button(L10n.t("制作副本", "Duplicate")) {
            model.duplicateRequests(ids: targets)
        }

        if !isMulti {
            Button(L10n.t("重命名", "Rename")) {
                if !selection.contains(request.id) {
                    model.selectOnly(request.id)
                }
                beginRename(id: request.id, currentName: request.name)
            }
            Button(L10n.t("复制为 cURL", "Copy as cURL")) {
                model.copyRequestAsCurl(id: request.id)
            }
            Menu(L10n.t("复制为代码", "Copy as Code")) {
                ForEach(CodeSnippetLanguage.allCases, id: \.self) { language in
                    Button(language.displayName) {
                        model.copyRequestAsCode(id: request.id, language: language)
                    }
                }
            }
        }

        Divider()

        if !isMulti {
            Button(L10n.t("在 Finder 中显示", "Reveal in Finder")) {
                if !selection.contains(request.id) {
                    model.selectOnly(request.id)
                }
                model.revealInFinder(requestID: request.id)
            }
            Divider()
        }

        Button(isMulti
            ? L10n.t("删除 \(targets.count) 项", "Delete \(targets.count) Items")
            : L10n.t("删除", "Delete"), role: .destructive) {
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
