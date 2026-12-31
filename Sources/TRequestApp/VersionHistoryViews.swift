import SwiftUI
import AppKit
import TRequestCore

/// 版本历史窗口（菜单「文件 → 版本历史…」⇧⌘G / 侧栏底部「版本历史」条打开）。
///
/// 左侧：快照时间线（按「今天 / 昨天 / 日期」分组，HH:mm + 相对时间 + 动作名 + 变更摘要）；
/// 右侧：选中快照的变更文件列表（A / M / D 徽标）+ 选中文件的行级 diff（等宽、增绿删红）；
/// 顶部：快照数 / 占用大小 +「清理旧快照…」；右列顶部「恢复此快照…」（整项目）与文件行「恢复此文件…」。
/// 窗口写法参考 `HistoryWindow`（独立 NSWindow，`AuxiliaryWindowHost` 关窗即释放，重开重建）。
@MainActor
enum VersionHistoryWindow {
    static let windowIdentifier = "tRequest.versionHistory"
    private static var host: AuxiliaryWindowHost?

    static func show(model: AppModel) {
        if let window = host?.window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let hosting = NSHostingController(rootView: VersionHistoryView().environmentObject(model))
        let candidate = NSWindow(contentViewController: hosting)
        candidate.title = L10n.t("版本历史", "Version History")
        candidate.identifier = NSUserInterfaceItemIdentifier(windowIdentifier)
        candidate.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        candidate.setContentSize(NSSize(width: 1000, height: 640))
        candidate.minSize = NSSize(width: 760, height: 480)
        candidate.isReleasedWhenClosed = false
        candidate.center()
        host = AuxiliaryWindowHost(window: candidate, onClose: { host = nil })
        candidate.makeKeyAndOrderFront(nil)
    }

    /// 关掉版本历史窗口（关窗即释放；测试 / 关停用）。
    static func close() {
        host?.window.close()
    }
}

/// 待确认的恢复操作（整项目或单个文件）。
enum VersionRestoreScope: Equatable {
    case whole(snapshotID: String)
    case file(snapshotID: String, path: String)
}

struct VersionHistoryView: View {
    @EnvironmentObject private var model: AppModel

    @State private var snapshots: [VersionSnapshot] = []
    @State private var changesBySnapshot: [String: [VersionFileChange]] = [:]
    @State private var statistics = VersionHistoryStatistics()
    @State private var selectedSnapshotID: String?
    @State private var changes: [VersionFileChange] = []
    @State private var selectedPath: String?
    @State private var diff: VersionFileDiff?
    @State private var diffError: String?
    @State private var restoreScope: VersionRestoreScope?
    @State private var showCleanupConfirm = false
    @State private var inlineStatus: String?

    var body: some View {
        Group {
            if model.projectURL == nil {
                ContentUnavailableView {
                    Label(L10n.t("没有打开项目", "No Project Open"), systemImage: "folder")
                } description: {
                    Text(L10n.t(
                        "先在主窗口新建或打开一个项目，这里会显示它的本地版本历史。",
                        "Create or open a project in the main window — its local version history is shown here."
                    ))
                }
            } else if snapshots.isEmpty {
                emptyState
            } else {
                HSplitView {
                    timelinePane
                        .frame(minWidth: 280, idealWidth: 320, maxWidth: 420, maxHeight: .infinity)
                    detailPane
                        .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .onAppear { reload() }
        .onChange(of: model.projectURL) { _, _ in
            selectedSnapshotID = nil
            selectedPath = nil
            inlineStatus = nil
            reload()
        }
        .onChange(of: model.versionRevision) { _, _ in
            reload()
        }
        .alert(restoreAlertTitle, isPresented: Binding(
            get: { restoreScope != nil },
            set: { if !$0 { restoreScope = nil } }
        )) {
            Button(L10n.t("恢复", "Restore"), role: .destructive) { performRestore() }
            Button(L10n.t("取消", "Cancel"), role: .cancel) { restoreScope = nil }
        } message: {
            Text(restoreAlertMessage)
        }
        .alert(L10n.t("清理旧快照？", "Clean Up Old Snapshots?"), isPresented: $showCleanupConfirm) {
            Button(L10n.t("清理", "Clean Up"), role: .destructive) { performCleanup() }
            Button(L10n.t("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.t(
                "按保留策略清理最旧的快照（最多 200 条 / 30 天 / 100 MB），并回收没有被任何快照引用的数据；最近 10 条不会被清理。",
                "Removes the oldest snapshots according to the retention policy (up to 200 snapshots / 30 days / 100 MB) and deletes blobs no snapshot references. The newest 10 snapshots are always kept."
            ))
        }
    }

    // MARK: - 左列：时间线

    private var timelinePane: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(L10n.t("版本历史", "Version History"))
                        .font(.headline)
                    Spacer()
                    Button(L10n.t("清理旧快照…", "Clean Up…")) {
                        showCleanupConfirm = true
                    }
                    .controlSize(.small)
                }
                Text(VersionHistoryFormatting.snapshotStatsSummary(
                    count: statistics.snapshotCount,
                    bytes: statistics.totalBytes
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
                if let inlineStatus {
                    Text(inlineStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            Hairline()
            List(selection: $selectedSnapshotID) {
                ForEach(VersionHistoryTimeline.sections(snapshots)) { section in
                    Section(section.title) {
                        ForEach(section.snapshots) { snapshot in
                            snapshotRow(snapshot)
                                .tag(snapshot.id)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
        }
        .onChange(of: selectedSnapshotID) { _, _ in
            loadSelectedSnapshot()
        }
    }

    private func snapshotRow(_ snapshot: VersionSnapshot) -> some View {
        let changes = changesBySnapshot[snapshot.id] ?? []
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(VersionHistoryFormatting.clockTime(snapshot.displayDate))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                Text(VersionHistoryFormatting.relative(snapshot.displayDate))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text(VersionHistoryFormatting.fileCount(snapshot.files.count))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(VersionHistoryFormatting.actionTitle(snapshot.action))
                .font(.system(size: 13))
                .lineLimit(1)
                .truncationMode(.tail)
            Text(VersionHistoryFormatting.changeCountsSummary(changes))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.vertical, 2)
    }

    // MARK: - 右列：变更文件 + diff

    private var detailPane: some View {
        VStack(spacing: 0) {
            detailHeader
            Hairline()
            if let snapshot = selectedSnapshot {
                HStack(spacing: 0) {
                    changeList(snapshot: snapshot)
                        .frame(minWidth: 200, idealWidth: 240, maxWidth: 320, maxHeight: .infinity)
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor))
                        .frame(width: 1)
                    diffPane
                        .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                Text(L10n.t("从左侧选一条快照查看它改了什么。", "Select a snapshot on the left to see what changed."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var detailHeader: some View {
        HStack(alignment: .center, spacing: 8) {
            if let snapshot = selectedSnapshot {
                VStack(alignment: .leading, spacing: 2) {
                    Text(VersionHistoryFormatting.actionTitle(snapshot.action))
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text(L10n.t(
                        "\(VersionHistoryFormatting.dayString(snapshot.displayDate)) \(VersionHistoryFormatting.clockTime(snapshot.displayDate)) · \(VersionHistoryFormatting.fileCount(snapshot.files.count)) · \(VersionHistoryFormatting.changeCountsSummary(changes))",
                        "\(VersionHistoryFormatting.dayString(snapshot.displayDate)) \(VersionHistoryFormatting.clockTime(snapshot.displayDate)) · \(VersionHistoryFormatting.fileCount(snapshot.files.count)) · \(VersionHistoryFormatting.changeCountsSummary(changes))"
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                }
                Spacer(minLength: 8)
                Button(L10n.t("恢复此快照…", "Restore Snapshot…")) {
                    restoreScope = .whole(snapshotID: snapshot.id)
                }
            } else {
                Text(L10n.t("快照详情", "Snapshot Details"))
                    .font(.callout.weight(.medium))
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func changeList(snapshot: VersionSnapshot) -> some View {
        Group {
            if changes.isEmpty {
                Text(L10n.t("这条快照与上一条相比没有文件变化。", "No file changes compared with the previous snapshot."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                List(selection: $selectedPath) {
                    ForEach(changes) { change in
                        changeRow(change, snapshot: snapshot)
                            .tag(change.path)
                            .contextMenu {
                                if snapshot.files.contains(where: { $0.path == change.path }) {
                                    Button(L10n.t("恢复此文件…", "Restore This File…")) {
                                        restoreScope = .file(snapshotID: snapshot.id, path: change.path)
                                    }
                                }
                            }
                    }
                }
                .listStyle(.inset)
            }
        }
        .onChange(of: selectedPath) { _, _ in
            loadSelectedDiff()
        }
    }

    private func changeRow(_ change: VersionFileChange, snapshot: VersionSnapshot) -> some View {
        HStack(spacing: 6) {
            Text(VersionHistoryFormatting.changeBadgeLetter(for: change.kind))
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(badgeColor(change.kind))
                .frame(width: 16, height: 16)
                .background(badgeColor(change.kind).opacity(0.16), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
            Text(change.path)
                .font(.system(size: 11, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .help("\(VersionHistoryFormatting.changeKindTitle(change.kind)) · \(change.path)")
    }

    private func badgeColor(_ kind: VersionChangeKind) -> Color {
        switch kind {
        case .added: return Color(nsColor: .systemGreen)
        case .modified: return Color(nsColor: .systemOrange)
        case .deleted: return Color(nsColor: .systemRed)
        }
    }

    private var diffPane: some View {
        VStack(spacing: 0) {
            diffHeader
            Hairline()
            diffBody
        }
    }

    private var diffHeader: some View {
        HStack(spacing: 6) {
            if let path = selectedPath, let change = changes.first(where: { $0.path == path }) {
                Text(VersionHistoryFormatting.changeBadgeLetter(for: change.kind))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(badgeColor(change.kind))
                    .frame(width: 16, height: 16)
                    .background(badgeColor(change.kind).opacity(0.16), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                Text(path)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if let diff {
                    Text(VersionHistoryFormatting.diffSummary(added: diff.addedLineCount, removed: diff.removedLineCount))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if let snapshotID = selectedSnapshotID, snapshotContains(path: path) {
                    Button(L10n.t("恢复此文件…", "Restore File…")) {
                        restoreScope = .file(snapshotID: snapshotID, path: path)
                    }
                    .controlSize(.small)
                }
            } else {
                Text("Diff")
                    .font(.callout.weight(.medium))
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var diffBody: some View {
        if let diffError {
            VStack(alignment: .leading, spacing: 6) {
                Label(L10n.t("无法读取差异", "Couldn't Load Diff"), systemImage: "exclamationmark.triangle")
                    .font(.callout)
                Text(diffError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if let diff {
            if diff.lines.isEmpty {
                Text(L10n.t("没有差异。", "No differences."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    ScrollView([.horizontal, .vertical]) {
                        Text(VersionDiffPresentation.attributed(diff.lines))
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if diff.truncated {
                        Hairline()
                        Text(L10n.t(
                            "差异过长，只显示前 \(diff.lines.count) 行。",
                            "Diff is long — showing the first \(diff.lines.count) lines."
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        } else {
            Text(L10n.t("从左侧选一个文件查看行级差异。", "Select a file on the left to see its line-by-line diff."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(L10n.t("还没有版本快照", "No Snapshots Yet"), systemImage: "clock.arrow.circlepath")
        } description: {
            Text(L10n.t(
                "保存请求或修改项目后会自动记录，可以在这里回看改动并一键恢复。",
                "Saving a request or changing the project records a snapshot automatically — come back here to review changes and restore them."
            ))
        }
    }

    // MARK: - 数据装载

    private var selectedSnapshot: VersionSnapshot? {
        guard let selectedSnapshotID else { return nil }
        return snapshots.first(where: { $0.id == selectedSnapshotID })
    }

    private func snapshotContains(path: String) -> Bool {
        selectedSnapshot?.files.contains(where: { $0.path == path }) ?? false
    }

    private func reload() {
        guard model.projectURL != nil else {
            snapshots = []
            changesBySnapshot = [:]
            statistics = VersionHistoryStatistics()
            changes = []
            diff = nil
            diffError = nil
            return
        }
        let list = model.versionSnapshots()
        snapshots = list
        statistics = model.versionStatistics()
        var map: [String: [VersionFileChange]] = [:]
        for (index, snapshot) in list.enumerated() {
            let older: VersionSnapshot? = index + 1 < list.count ? list[index + 1] : nil
            map[snapshot.id] = VersionHistoryStore.changes(from: older, to: snapshot)
        }
        changesBySnapshot = map
        if let selected = selectedSnapshotID, list.contains(where: { $0.id == selected }) {
            loadSelectedSnapshot(reloadChanges: false)
        } else {
            selectedSnapshotID = list.first?.id
            // `onChange` 也会触发，这里显式调用一次保证首次出现时立即装载。
            loadSelectedSnapshot()
        }
    }

    private func loadSelectedSnapshot(reloadChanges: Bool = true) {
        guard let id = selectedSnapshotID else {
            changes = []
            selectedPath = nil
            diff = nil
            diffError = nil
            return
        }
        if reloadChanges || changesBySnapshot[id] != changes {
            let updated = changesBySnapshot[id] ?? model.versionChanges(for: id)
            if changes != updated {
                changes = updated
                if let path = selectedPath, updated.contains(where: { $0.path == path }) {
                    // 保持原选中文件
                } else {
                    selectedPath = updated.first?.path
                }
            }
        }
        loadSelectedDiff()
    }

    private func loadSelectedDiff() {
        guard let snapshotID = selectedSnapshotID, let path = selectedPath else {
            diff = nil
            diffError = nil
            return
        }
        switch model.versionDiff(snapshotID: snapshotID, path: path, against: .previousSnapshot) {
        case .success(let value):
            diff = value
            diffError = nil
        case .failure(let error):
            diff = nil
            diffError = error.description
        }
    }

    // MARK: - 恢复 / 清理

    private var restoreAlertTitle: String {
        switch restoreScope {
        case .file(_, let path):
            return L10n.t("恢复文件 \(path)？", "Restore \(path)?")
        default:
            return L10n.t("恢复此快照（整项目）？", "Restore This Snapshot (Whole Project)?")
        }
    }

    private var restoreAlertMessage: String {
        switch restoreScope {
        case .file(let snapshotID, let path):
            let restorable = model.versionSnapshots().first(where: { $0.id == snapshotID })?.files.contains(where: { $0.path == path }) ?? false
            if restorable {
                return L10n.t(
                    "会用快照里的内容覆盖当前的 \(path)；其它文件不动。恢复前会自动记一条「恢复前」快照，可再恢复回来。",
                    "This overwrites the current \(path) with the snapshot's content. Other files stay as they are. A “Before Restore” snapshot is recorded first, so you can undo the restore."
                )
            }
            return L10n.t(
                "这条快照里没有这个文件（它在这条快照里已被删除）。请选择更早的快照来恢复它。",
                "This snapshot doesn't contain this file — it was deleted in this snapshot. Pick an earlier snapshot to restore it."
            )
        default:
            return L10n.t(
                "会用快照里的内容覆盖当前项目文件（collections / environments / project.json 等），并删掉快照里没有的项目文件；不动 .trequest/ 和其它文件。恢复前会自动记一条「恢复前」快照，可再恢复回来。",
                "This overwrites the current project files (collections, environments, project.json, …) with the snapshot and removes project files that aren't in it; .trequest/ and other files are untouched. A “Before Restore” snapshot is recorded first, so you can undo the restore."
            )
        }
    }

    private func performRestore() {
        guard let scope = restoreScope else { return }
        restoreScope = nil
        let ok: Bool
        switch scope {
        case .whole(let snapshotID):
            ok = model.restoreVersionSnapshot(id: snapshotID)
        case .file(let snapshotID, let path):
            ok = model.restoreVersionSnapshot(id: snapshotID, paths: [path])
        }
        inlineStatus = model.message
        _ = ok
        reload()
    }

    private func performCleanup() {
        _ = model.runVersionGarbageCollection()
        inlineStatus = model.message
        reload()
    }
}

/// 侧栏底部的「版本历史」条：最近一次快照时间 / 条数，点击打开版本历史窗口（没有项目时不显示）。
struct SidebarVersionHistoryBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Button {
            VersionHistoryWindow.show(model: model)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(L10n.t("版本历史", "Version History"))
                    .font(.system(size: 11))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if model.versionSnapshotCount > 0 {
                    Text("\(model.versionSnapshotCount) · \(VersionHistoryFormatting.relative(model.versionLatestSnapshotAt))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.t("打开版本历史 (⇧⌘G)", "Open Version History (⇧⌘G)"))
    }
}
