import SwiftUI

/// 侧栏：集合（可折叠）+ 请求列表，支持搜索、右键菜单、拖拽排序。
struct SidebarView: View {
    @EnvironmentObject private var model: AppModel

    @State private var searchText = ""
    @State private var renameTargetID: UUID?
    @State private var renameText = ""
    @State private var showRenameAlert = false
    @State private var deleteTarget: SidebarRequest?
    @State private var showDeleteConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $model.selectedRequestID) {
                ForEach(filteredSections) { section in
                    Section(isExpanded: expansion(for: section.id)) {
                        ForEach(section.requests) { request in
                            SidebarRow(request: request)
                                .tag(request.id)
                                .contextMenu { rowMenu(for: request) }
                                .draggable(request.id.uuidString)
                                .dropDestination(for: String.self) { items, _ in
                                    dropBefore(items, targetID: request.id)
                                }
                        }
                    } header: {
                        sectionHeader(section)
                    }
                }
            }
            .listStyle(.sidebar)
            .searchable(text: $searchText, placement: .sidebar, prompt: "搜索请求")

            Hairline()
            footerBar
        }
        .alert("重命名请求", isPresented: $showRenameAlert, presenting: renameTargetID) { id in
            TextField("请求名称", text: $renameText)
            Button("重命名") {
                model.renameRequest(id: id, to: renameText)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("输入新的请求名称。")
        }
        .confirmationDialog(
            deleteTarget.map { "删除请求「\($0.name)」？" } ?? "删除请求？",
            isPresented: $showDeleteConfirm,
            presenting: deleteTarget
        ) { target in
            Button("删除请求", role: .destructive) {
                model.deleteRequest(id: target.id)
            }
            Button("取消", role: .cancel) {}
        } message: { target in
            Text("会从集合文件里删掉「\(target.name)」，不能撤销。")
        }
    }

    // MARK: - 过滤与折叠

    private var filteredSections: [SidebarSection] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !keyword.isEmpty else { return model.sidebarSections }
        return model.sidebarSections.compactMap { section in
            let hits = section.requests.filter { request in
                request.name.lowercased().contains(keyword)
                    || request.method.displayName.lowercased().contains(keyword)
                    || request.path.joined(separator: " ").lowercased().contains(keyword)
            }
            guard !hits.isEmpty else { return nil }
            return SidebarSection(id: section.id, title: section.title, requests: hits)
        }
    }

    private func expansion(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { !model.collapsedCollectionIDs.contains(id) },
            set: { expanded in
                if expanded {
                    model.collapsedCollectionIDs.remove(id)
                } else {
                    model.collapsedCollectionIDs.insert(id)
                }
            }
        )
    }

    // MARK: - 集合标题

    private func sectionHeader(_ section: SidebarSection) -> some View {
        HStack(spacing: 6) {
            Text(section.title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 4)
            Text("\(section.requests.count)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .contextMenu {
            Button("在 Finder 中显示集合文件") {
                model.revealInFinder(collectionID: section.id)
            }
            Button(expansion(for: section.id).wrappedValue ? "折叠" : "展开") {
                let expanded = expansion(for: section.id)
                expanded.wrappedValue.toggle()
            }
        }
        .dropDestination(for: String.self) { items, _ in
            dropToEnd(items, collectionID: section.id)
        }
    }

    // MARK: - 行内右键菜单

    @ViewBuilder
    private func rowMenu(for request: SidebarRequest) -> some View {
        Button("重命名…") {
            renameTargetID = request.id
            renameText = request.name
            showRenameAlert = true
        }
        Button("复制") {
            model.duplicateRequest(id: request.id)
        }
        Divider()
        Button("在 Finder 中显示") {
            model.revealInFinder(requestID: request.id)
        }
        Divider()
        Button("删除", role: .destructive) {
            deleteTarget = request
            showDeleteConfirm = true
        }
    }

    // MARK: - 拖拽

    private func dropBefore(_ items: [String], targetID: UUID) -> Bool {
        guard let payload = items.first, let draggedID = UUID(uuidString: payload) else { return false }
        return model.moveRequest(id: draggedID, before: targetID)
    }

    private func dropToEnd(_ items: [String], collectionID: UUID) -> Bool {
        guard let payload = items.first, let draggedID = UUID(uuidString: payload) else { return false }
        return model.moveRequest(id: draggedID, toEndOfCollection: collectionID)
    }

    // MARK: - 底部条

    private var footerBar: some View {
        HStack(spacing: 6) {
            Button {
                model.newRequest()
            } label: {
                Label("新建请求", systemImage: "plus")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("新建请求 (⌘N)")
            .disabled(model.projectURL == nil)

            Spacer()

            Button {
                model.revealProjectInFinder()
            } label: {
                Label("在 Finder 中显示项目", systemImage: "folder")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .help("在 Finder 中显示项目目录")
            .disabled(model.projectURL == nil)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }
}

/// 侧栏一行：方法色块 + 请求名（+ 分组路径）。
struct SidebarRow: View {
    let request: SidebarRequest

    var body: some View {
        HStack(spacing: 8) {
            Text(request.method.displayName)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(request.method.uiTint)
                .frame(width: 46, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(request.name)
                    .lineLimit(1)
                if !request.path.isEmpty {
                    Text(request.path.joined(separator: " / "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}
