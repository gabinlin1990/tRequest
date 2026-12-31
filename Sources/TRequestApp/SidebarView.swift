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
    /// 当前鼠标悬停的行（请求行 hover 时才显示行尾「⋯」按钮；集合 / 分组标题的按钮常显）。
    @State private var hoveredItemID: UUID?

    var body: some View {
        // 扁平行列表：集合标题 / 分组 / 请求都是同一层里的行，层级只靠 `depth` 缩进表达
        //（不再用嵌套 Section——分组任意嵌套时嵌套 Section 的缩进 / 展开 / 落点不可控）。
        List(selection: $model.selectedRequestIDs) {
            ForEach(listRows) { row in
                rowView(row)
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
        .safeAreaInset(edge: .top, spacing: 0) {
            // 侧栏顶部项目区：项目名 + 路径（缩略、悬停看完整路径）+「新建请求」按钮 + 项目菜单。
            if model.projectURL != nil {
                VStack(spacing: 0) {
                    SidebarProjectHeader()
                    Hairline()
                }
                .background(.bar)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // 侧栏底部「版本历史」条（最近快照时间 / 条数，点开版本历史窗口）；没有项目时不显示。
            if model.projectURL != nil {
                VStack(spacing: 0) {
                    Hairline()
                    SidebarVersionHistoryBar()
                }
                .background(.bar)
            }
        }
        .onChange(of: model.editingSidebarID) { _, newValue in
            // 菜单「重命名」/ 新建分组等由 AppModel 直接设 editingSidebarID 时，这里补上行内改名的初始文本。
            guard let newValue, let name = model.sidebarItemName(for: newValue) else { return }
            if renameDraft != name { renameDraft = name }
        }
        .onDisappear {
            headerClickTask?.cancel()
            headerClickTask = nil
        }
        // 删除集合 / 分组的确认弹窗（破坏性操作先确认）：内容来自 model.pendingSidebarDeletion，
        // 由菜单动作 `performSidebarAction(.deleteCollection / .deleteGroup)` 填上；确认后真正删除。
        .alert(
            model.pendingSidebarDeletion?.title ?? L10n.t("删除？", "Delete?"),
            isPresented: deleteConfirmationShown,
            presenting: model.pendingSidebarDeletion
        ) { confirmation in
            Button(confirmation.cancelTitle, role: .cancel) { model.cancelPendingSidebarDeletion() }
            Button(confirmation.confirmTitle, role: .destructive) { model.confirmPendingSidebarDeletion() }
        } message: { confirmation in
            Text(confirmation.message)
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

    /// 删除确认弹窗是否显示（绑到 `model.pendingSidebarDeletion != nil`；弹窗被关掉时清空）。
    private var deleteConfirmationShown: Binding<Bool> {
        Binding(
            get: { model.pendingSidebarDeletion != nil },
            set: { if !$0 { model.cancelPendingSidebarDeletion() } }
        )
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

    /// 当前展开状态下的扁平行列表（集合标题 + 可见的分组 / 请求，按树顺序）。
    private var listRows: [SidebarListRow] {
        SidebarListRowBuilder.rows(
            sections: filteredSections,
            collapsed: model.collapsedCollectionIDs,
            isSearching: isSearching
        )
    }

    // MARK: - 列表内容

    @ViewBuilder
    private func rowView(_ row: SidebarListRow) -> some View {
        switch row.kind {
        case .collection(let id, _, _):
            if let section = filteredSections.first(where: { $0.id == id }) {
                sectionHeader(section)
            }
        case .group(let id, let name, let collectionID, let requestCount, let subgroupCount, let isExpanded):
            groupHeader(
                id: id,
                name: name,
                collectionID: collectionID,
                depth: row.depth,
                requestCount: requestCount,
                subgroupCount: subgroupCount,
                isExpanded: isExpanded
            )
        case .request(let request, _):
            requestRow(request, depth: row.depth)
        }
    }

    @ViewBuilder
    private func requestRow(_ request: SidebarRequest, depth: Int = 1) -> some View {
        let isEditing = model.editingSidebarID == request.id
        let showsAccessory = SidebarActions.showsAccessories(
            kind: .request,
            hovered: hoveredItemID == request.id,
            selected: model.selectedRequestIDs.contains(request.id)
        )
        let row = HStack(spacing: 2) {
            SidebarRow(
                request: request,
                editingText: isEditing ? $renameDraft : nil,
                onCommitRename: { text in commitRename(id: request.id, to: text) },
                onCancelRename: { cancelRename() }
            )
            if !isEditing {
                // 请求行「⋯」菜单按钮：hover 或选中时显示（右键菜单照旧可用）。borderless 的 Menu
                // 不会抢走 List 原生选择 / 多选；不用 onTapGesture，避免吞掉行选择。
                Menu {
                    rowMenu(for: request)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(.secondary)
                .opacity(showsAccessory ? 1 : 0)
                .allowsHitTesting(showsAccessory)
                .help(L10n.t("更多操作：重命名、制作副本、删除…", "More: rename, duplicate, delete…"))
                .accessibilityLabel(L10n.t("请求操作", "Request Actions"))
            }
        }
        .padding(.leading, SidebarListRowBuilder.indent(forDepth: depth))
        .onHover { hovering in updateHover(id: request.id, hovering: hovering) }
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

    /// 更新悬停行（只记当前这一行，移出时清掉自己）。
    private func updateHover(id: UUID, hovering: Bool) {
        if hovering {
            hoveredItemID = id
        } else if hoveredItemID == id {
            hoveredItemID = nil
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
        HStack(spacing: 2) {
            // 标题正文单独包一层再记行框：右侧「+ / ⋯」按钮不算进标题行框，
            // 否则旁路指针会把点按钮当成「单击标题 → 折叠」。
            HStack(spacing: 4) {
                // 展开 / 折叠箭头（集合也可折叠；和分组行同一个 collapsedCollectionIDs 状态）
                let collectionExpanded = isSearching || !model.collapsedCollectionIDs.contains(section.id)
                Button {
                    model.toggleSidebarCollapsed(id: section.id)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(collectionExpanded ? 90 : 0))
                        .frame(width: 14, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(collectionExpanded ? L10n.t("折叠集合", "Collapse Collection") : L10n.t("展开集合", "Expand Collection"))
                .accessibilityLabel(collectionExpanded ? L10n.t("折叠集合", "Collapse Collection") : L10n.t("展开集合", "Expand Collection"))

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
                        .help(L10n.t("集合内 \(section.requests.count) 个请求", "\(section.requests.count) request(s) in this collection"))
                }
            }
            .background(frameReader(section.id))
            .contentShape(Rectangle())

            if model.editingSidebarID != section.id {
                collectionHeaderButtons(section)
            }
        }
        .contextMenu { collectionHeaderMenu(section) }
        .dropDestination(for: RequestDragPayload.self) { payloads, _ in
            dropIntoCollection(payloads, collectionID: section.id)
        } isTargeted: { targeted in
            updateDropTarget(section.id, targeted: targeted)
        }
        .background(dropHighlight(section.id))
    }

    /// 分组行：缩进 + 展开 / 折叠箭头 + 分组图标 + 名字（可改名）+ 请求计数 + 行尾按钮。
    private func groupHeader(
        id: UUID,
        name: String,
        collectionID: UUID,
        depth: Int,
        requestCount: Int,
        subgroupCount: Int,
        isExpanded: Bool
    ) -> some View {
        HStack(spacing: 2) {
            HStack(spacing: 4) {
                // 展开 / 折叠箭头（和单击标题的旁路折叠走同一个 collapsedCollectionIDs 状态；
                // 点中后状态已变，旁路监听 250ms 后的检查会跳过，不会二次切换）
                Button {
                    model.toggleSidebarCollapsed(id: id)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 14, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isExpanded ? L10n.t("折叠分组", "Collapse Group") : L10n.t("展开分组", "Expand Group"))
                .accessibilityLabel(isExpanded ? L10n.t("折叠分组", "Collapse Group") : L10n.t("展开分组", "Expand Group"))

                Image(systemName: isExpanded ? "folder" : "folder.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.editingSidebarID == id {
                    InlineTextField(
                        text: $renameDraft,
                        fontSize: 12,
                        fontWeight: .medium,
                        onCommit: { commitRename(id: id, to: $0) },
                        onCancel: { cancelRename() }
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(name)
                        .font(.subheadline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(requestCount)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .help(subgroupCount > 0
                              ? L10n.t("分组内 \(requestCount) 个请求、\(subgroupCount) 个子分组", "\(requestCount) request(s) and \(subgroupCount) subgroup(s) in this group")
                              : L10n.t("分组内 \(requestCount) 个请求", "\(requestCount) request(s) in this group"))
                }
            }
            .background(frameReader(id))
            .contentShape(Rectangle())

            if model.editingSidebarID != id {
                groupHeaderButtons(id: id, name: name, collectionID: collectionID)
            }
        }
        .padding(.leading, SidebarListRowBuilder.indent(forDepth: depth))
        .contextMenu { groupHeaderMenu(id: id, collectionID: collectionID) }
        .dropDestination(for: RequestDragPayload.self) { payloads, _ in
            dropIntoGroup(payloads, groupID: id, collectionID: collectionID)
        } isTargeted: { targeted in
            updateDropTarget(id, targeted: targeted)
        }
        .background(dropHighlight(id))
    }

    // MARK: - 标题右侧小按钮（+ / ⋯，常显）

    /// 集合标题右侧：「+」直接在该集合下新建请求；「⋯」菜单（新建分组 / 重命名 / 集合设置… / 运行 / 导出…）。
    private func collectionHeaderButtons(_ section: SidebarSection) -> some View {
        HStack(spacing: 0) {
            Button {
                model.performSidebarAction(.newRequest, target: .collection(section.id))
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(L10n.t("在「\(section.title)」中新建请求", "New Request in “\(section.title)”"))
            .accessibilityLabel(L10n.t("在「\(section.title)」中新建请求", "New Request in “\(section.title)”"))

            Menu {
                collectionHeaderMenu(section)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 20, height: 18)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.secondary)
            .help(L10n.t("集合操作：新建分组、重命名、运行集合、导出…", "Collection actions: new group, rename, run, export…"))
            .accessibilityLabel(L10n.t("集合操作", "Collection Actions"))
        }
    }

    /// 分组标题右侧：「+」菜单（在此分组里新建请求 / 新建子分组）；「⋯」菜单（同上 + 重命名 / 分组设置…）。
    private func groupHeaderButtons(id: UUID, name: String, collectionID: UUID) -> some View {
        HStack(spacing: 0) {
            Menu {
                Button(SidebarActions.menuTitle(for: .newRequest, kind: .group)) {
                    model.performSidebarAction(.newRequest, target: .group(id, collectionID: collectionID))
                }
                Button(SidebarActions.menuTitle(for: .newGroup, kind: .group)) {
                    model.performSidebarAction(.newGroup, target: .group(id, collectionID: collectionID))
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.secondary)
            .help(L10n.t("在「\(name)」中新建请求或子分组", "New Request or Subgroup in “\(name)”"))
            .accessibilityLabel(L10n.t("在「\(name)」中新建请求或子分组", "New Request or Subgroup in “\(name)”"))

            Menu {
                groupHeaderMenu(id: id, collectionID: collectionID)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 20, height: 18)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(.secondary)
            .help(L10n.t("分组操作：新建请求 / 子分组、重命名、分组设置…", "Group actions: new request / subgroup, rename, settings…"))
            .accessibilityLabel(L10n.t("分组操作", "Group Actions"))
        }
    }

    // MARK: - 标题菜单（右键菜单与 ⋯ 菜单共用）

    @ViewBuilder
    private func collectionHeaderMenu(_ section: SidebarSection) -> some View {
        let target = SidebarActionTarget.collection(section.id)
        ForEach(SidebarActions.moreMenuActions(for: .collection), id: \.self) { action in
            if SidebarActions.showsDivider(before: action, in: .collection) {
                Divider()
            }
            if action == .toggleCollapse {
                Button(model.collapsedCollectionIDs.contains(section.id)
                    ? L10n.t("展开", "Expand")
                    : L10n.t("折叠", "Collapse")) {
                    model.performSidebarAction(.toggleCollapse, target: target)
                }
            } else if action == .deleteCollection {
                Button(SidebarActions.menuTitle(for: action, kind: .collection), role: .destructive) {
                    model.performSidebarAction(action, target: target)
                }
            } else {
                Button(SidebarActions.menuTitle(for: action, kind: .collection)) {
                    model.performSidebarAction(action, target: target)
                }
            }
        }
    }

    @ViewBuilder
    private func groupHeaderMenu(id: UUID, collectionID: UUID) -> some View {
        let target = SidebarActionTarget.group(id, collectionID: collectionID)
        ForEach(SidebarActions.moreMenuActions(for: .group), id: \.self) { action in
            if SidebarActions.showsDivider(before: action, in: .group) {
                Divider()
            }
            if action == .deleteGroup {
                Button(SidebarActions.menuTitle(for: action, kind: .group), role: .destructive) {
                    model.performSidebarAction(action, target: target)
                }
            } else {
                Button(SidebarActions.menuTitle(for: action, kind: .group)) {
                    model.performSidebarAction(action, target: target)
                }
            }
        }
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
        let targets = contextTargets(for: request)
        let isMulti = targets.count > 1

        if isMulti {
            Text(L10n.t("已选 \(targets.count) 项", "\(targets.count) selected"))
            Divider()
        }

        // 动作顺序来自 `SidebarActions.moreMenuActions(for: .request)`（和 ⋯ 菜单同一份）。
        ForEach(SidebarActions.moreMenuActions(for: .request), id: \.self) { action in
            if SidebarActions.showsDivider(before: action, in: .request) {
                Divider()
            }
            requestMenuAction(action, request: request, targets: targets, isMulti: isMulti)
        }
    }

    @ViewBuilder
    private func requestMenuAction(
        _ action: SidebarAction,
        request: SidebarRequest,
        targets: Set<UUID>,
        isMulti: Bool
    ) -> some View {
        let target = SidebarActionTarget.request(request.id)
        switch action {
        case .newGroup:
            // 多选时标题写明包含哪些；单个请求直接走 canonical 标题（带快捷键提示）
            Button(isMulti
                ? L10n.t("新建分组…（包含所选 \(targets.count) 项）", "New Group… (with \(targets.count) selected)")
                : SidebarActions.menuTitle(for: .newGroup, kind: .request)) {
                createGroup(targets: targets)
            }
        case .moveToGroup:
            Menu(SidebarActions.title(for: .moveToGroup, kind: .request)) {
                if let collectionID = targetCollectionID(for: targets) {
                    // 「集合顶层」：放到集合根层末尾（不属于任何分组）
                    Button(L10n.t("集合顶层", "Collection Top")) {
                        model.moveRequests(ids: targets, intoGroup: nil, inCollection: collectionID)
                    }
                    let items = GroupMoveMenu.items(in: model.collections.first(where: { $0.id == collectionID }))
                    if !items.isEmpty {
                        Divider()
                        // 嵌套菜单：每个分组一项；有子分组的渲染成子 Menu（第一项是移入本分组，后面跟子分组）
                        moveToGroupItems(items, targets: targets, collectionID: collectionID)
                    }
                    Divider()
                }
                Button(L10n.t("移出分组", "Remove from Group")) {
                    model.ungroupRequests(ids: targets)
                }
                .disabled(!model.hasGroupedSelection(targets))
            }
        case .duplicate:
            Button(SidebarActions.menuTitle(for: .duplicate, kind: .request)) {
                model.duplicateRequests(ids: targets)
            }
        case .rename:
            if !isMulti {
                Button(SidebarActions.menuTitle(for: .rename, kind: .request)) {
                    model.performSidebarAction(.rename, target: target)
                }
            }
        case .copyAsCurl:
            if !isMulti {
                Button(SidebarActions.menuTitle(for: .copyAsCurl, kind: .request)) {
                    _ = model.performSidebarAction(.copyAsCurl, target: target)
                }
            }
        case .copyAsCode:
            if !isMulti {
                Menu(SidebarActions.title(for: .copyAsCode, kind: .request)) {
                    ForEach(CodeSnippetLanguage.allCases, id: \.self) { language in
                        Button(language.displayName) {
                            model.copyRequestAsCode(id: request.id, language: language)
                        }
                    }
                }
            }
        case .revealInFinder:
            if !isMulti {
                Button(SidebarActions.menuTitle(for: .revealInFinder, kind: .request)) {
                    model.performSidebarAction(.revealInFinder, target: target)
                }
            }
        case .delete:
            Button(isMulti
                ? L10n.t("删除 \(targets.count) 项", "Delete \(targets.count) Items")
                : SidebarActions.menuTitle(for: .delete, kind: .request), role: .destructive) {
                model.performSidebarAction(.delete, target: target)
            }
        default:
            EmptyView()
        }
    }

    /// 「移动到分组」嵌套菜单：有子分组的分组套一层子 `Menu`（先给「移入本分组」，再跟子分组），
    /// 叶子分组直接是 `Button`。顺序与侧栏树一致。
    /// 递归函数没法用不透明的 `some View` 返回类型（类型会自引用），所以返回 AnyView；
    /// 分组数量很小，这点类型擦除开销可以忽略。
    private func moveToGroupItems(
        _ items: [GroupMoveMenuItem],
        targets: Set<UUID>,
        collectionID: UUID
    ) -> AnyView {
        AnyView(ForEach(items) { item in
            if item.hasChildren {
                Menu(item.name) {
                    Button(L10n.t("移入「\(item.name)」", "Move into “\(item.name)”")) {
                        model.moveRequests(ids: targets, intoGroup: item.id, inCollection: collectionID)
                    }
                    Divider()
                    moveToGroupItems(item.children, targets: targets, collectionID: collectionID)
                }
            } else {
                Button(item.name) {
                    model.moveRequests(ids: targets, intoGroup: item.id, inCollection: collectionID)
                }
            }
        })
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
