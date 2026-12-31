import Foundation
import TRequestCore

/// 本地版本历史的 AppModel 部分（状态定义在 `AppModel.swift` 的「本地版本历史」节；
/// 纯逻辑与界面格式化在 `VersionHistorySupport.swift`，界面在 `VersionHistoryViews.swift`）。
///
/// 触发点（都在主线程、同步；项目文件是 ≤ 1 MB 的 JSON，扫描 + 哈希开销很小）：
/// - `apply(store:)` 成功打开 / 新建项目 → `打开项目`（内容没变时不会重复建）；
/// - 自动保存 `persistDraft(announce: false)` → `自动保存`（可合并：2 分钟窗口内只更新最近一条）；
/// - 显式保存 ⌘S `persistDraft(announce: true)` → `保存请求`（立即新建）；
/// - `applyCollectionChange(named:)` 的每个明确动作（导入 / 删除 / 重命名 / 移动 / 改设置…）→ 动作名（立即新建）；
/// - 删除请求 / 删除环境前 → `删除前`；撤销 / 重做 → `撤销` / `重做`；环境批量保存 → `修改环境`（可合并）；
/// - 恢复快照：Core 在写回前自动抓 `恢复前`，App 重新载入项目后再抓 `恢复`。
///
/// 快照采集**不进撤销栈**（`WorkspaceUndoHistory` 只管集合树编辑）；恢复快照会重新载入项目，
/// 因此撤销栈会被清空（`apply(store:)` 里的 `history.removeAllActions()`）。
extension AppModel {

    // MARK: - 绑定 / 重置

    /// 换项目时清空版本历史状态（`apply(store:)` 开头调；新项目的存储在加载完成后绑定）。
    func resetVersionHistoryForProjectChange() {
        versionStore = nil
        versionSnapshotCount = 0
        versionLatestSnapshotAt = nil
        versionRevision += 1
    }

    /// 为项目建版本历史存储并刷新统计（`apply(store:)` 末尾调）。
    func bindVersionHistory(for projectRoot: URL?) {
        guard let projectRoot else {
            versionStore = nil
            versionSnapshotCount = 0
            versionLatestSnapshotAt = nil
            versionRevision += 1
            return
        }
        versionStore = VersionHistoryStore(projectRootURL: projectRoot, policy: versionHistoryPolicy)
        refreshVersionSummary()
        versionRevision += 1
    }

    // MARK: - 采集

    /// 版本快照的后台串行队列：同一个 `VersionHistoryStore` 的 capture 都在这条队列上排队（不并发写）。
    private static let versionSnapshotQueue = DispatchQueue(
        label: "io.github.gabinlin1990.trequest.versionSnapshot",
        qos: .utility
    )

    /// 抓一条版本快照（内容与最近一条一致时返回 nil，不会重复建）。
    /// - Parameters:
    ///   - action: 生成原因（时间线显示；自动保存类合并时要求同名 action）。
    ///   - coalescable: 自动保存类：窗口内合并进最近一条，不新增条目。
    ///
    /// 线程模型（`versionSnapshotCapturesInBackground == true` 时）：
    /// - `coalescable`（自动保存，发请求成功 / 编辑防抖后触发）：丢给后台串行队列，**立即返回 nil**，
    ///   不在主线程扫盘 / 哈希 / 写 blob（基准 `93a9800` 里发请求后主线程同步抓快照是 RT 与峰值的一部分）；
    ///   完成后回主线程刷新 `versionSnapshotCount` / `versionRevision`；
    /// - 显式动作：仍在主线程要结果（调用方马上用），但经同一条队列 `sync` 与后台任务互斥。
    @discardableResult
    func captureVersionSnapshot(action: String, coalescable: Bool = false) -> VersionSnapshot? {
        guard let versionStore, store != nil else { return nil }
        let now = versionHistoryClock()
        guard versionSnapshotCapturesInBackground else {
            let snapshot = versionStore.capture(action: action, coalescable: coalescable, now: now)
            refreshVersionSummary()
            if snapshot != nil {
                versionRevision += 1
            }
            return snapshot
        }
        let box = VersionStoreBox(versionStore)
        if coalescable {
            Self.versionSnapshotQueue.async { [weak self] in
                _ = box.store.capture(action: action, coalescable: true, now: now)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.refreshVersionSummary()
                    self.versionRevision += 1
                }
            }
            return nil
        }
        var snapshot: VersionSnapshot?
        Self.versionSnapshotQueue.sync {
            snapshot = box.store.capture(action: action, coalescable: false, now: now)
        }
        refreshVersionSummary()
        if snapshot != nil {
            versionRevision += 1
        }
        return snapshot
    }

    /// 轻量刷新快照数 / 最新快照时间（侧栏条与窗口统计用）。
    func refreshVersionSummary() {
        guard let versionStore else {
            versionSnapshotCount = 0
            versionLatestSnapshotAt = nil
            return
        }
        let stats = versionStore.statistics()
        if versionSnapshotCount != stats.snapshotCount { versionSnapshotCount = stats.snapshotCount }
        if versionLatestSnapshotAt != stats.latestSnapshotAt { versionLatestSnapshotAt = stats.latestSnapshotAt }
    }

    // MARK: - 查询（版本历史窗口用）

    /// 全部有效快照（新的在前）。
    func versionSnapshots() -> [VersionSnapshot] {
        versionStore?.listSnapshots() ?? []
    }

    /// 某条快照相对上一条的变更文件列表。
    func versionChanges(for snapshotID: String) -> [VersionFileChange] {
        versionStore?.changes(for: snapshotID) ?? []
    }

    /// 某条快照统计（快照数 / 占用大小等）。
    func versionStatistics() -> VersionHistoryStatistics {
        versionStore?.statistics() ?? VersionHistoryStatistics()
    }

    /// 单文件行级 diff（`.previousSnapshot` = 这一条快照改了什么；`.current` = 快照 vs 当前磁盘）。
    func versionDiff(
        snapshotID: String,
        path: String,
        against baseline: VersionDiffBaseline
    ) -> Result<VersionFileDiff, VersionHistoryError> {
        guard let versionStore else {
            return .failure(.snapshotNotFound(snapshotID))
        }
        do {
            return .success(try versionStore.fileDiff(snapshotID: snapshotID, path: path, against: baseline))
        } catch let error as VersionHistoryError {
            return .failure(error)
        } catch {
            return .failure(.writeFailed(path: path, error.localizedDescription))
        }
    }

    // MARK: - 恢复

    /// 从快照恢复：`paths == nil` 整项目恢复；非 nil 只恢复这些文件。
    ///
    /// 流程：Core `restore`（预检 blob → 抓「恢复前」→ 写回 / 删除快照外文件）→ 重新载入项目（不进撤销栈、
    /// 不重复抓「打开项目」）→ 尽量恢复原来的选区 → 抓一条「恢复」快照 → 刷新统计。
    @discardableResult
    func restoreVersionSnapshot(id: String, paths: [String]? = nil) -> Bool {
        guard let versionStore, store != nil else {
            message = L10n.t("请先新建或打开一个项目", "Create or open a project first")
            return false
        }
        let previousSelection = selectedRequestIDs
        let previousPrimary = primaryRequestID
        do {
            let report = try versionStore.restore(
                snapshotID: id,
                paths: paths,
                preRestoreAction: L10n.t("恢复前", "Before Restore"),
                now: versionHistoryClock()
            )
            let reloaded = try ProjectStore.loadProject(at: versionStore.projectRootURL)
            apply(store: reloaded, captureVersion: false)
            // 尽量保持原来的选中（还在就选回去；不在了就沿用 apply 选的第一条请求）。
            if let primary = previousPrimary, requestExists(id: primary) {
                let surviving = previousSelection.filter { requestExists(id: $0) }
                applySelection(surviving.isEmpty ? [primary] : surviving, primary: primary)
            }
            _ = captureVersionSnapshot(action: L10n.t("恢复", "Restore"))
            if let paths, paths.count == 1, let restored = report.restoredFiles.first {
                message = L10n.t("已恢复文件：\(restored)", "Restored file: \(restored)")
            } else if report.removedFiles.isEmpty {
                message = L10n.t("已恢复 \(report.restoredFiles.count) 个文件", "Restored \(report.restoredFiles.count) files")
            } else {
                message = L10n.t(
                    "已恢复 \(report.restoredFiles.count) 个文件，删除了 \(report.removedFiles.count) 个快照里没有的文件",
                    "Restored \(report.restoredFiles.count) files and removed \(report.removedFiles.count) that were not in the snapshot"
                )
            }
            return true
        } catch {
            message = L10n.t("恢复失败：\(describe(error))", "Restore failed: \(describe(error))")
            return false
        }
    }

    // MARK: - 立即清理

    /// 立即按策略清理旧快照 + 回收未引用 blob（窗口「清理旧快照」按钮）。
    @discardableResult
    func runVersionGarbageCollection() -> VersionGCReport? {
        guard let versionStore, store != nil else { return nil }
        let report = versionStore.gc(now: versionHistoryClock())
        refreshVersionSummary()
        versionRevision += 1
        if report.removedSnapshots.isEmpty && report.removedBlobs.isEmpty {
            message = L10n.t("没有需要清理的旧快照", "No old snapshots to clean up")
        } else {
            message = L10n.t(
                "已清理 \(report.removedSnapshots.count) 条旧快照、\(report.removedBlobs.count) 个未引用数据",
                "Cleaned up \(report.removedSnapshots.count) old snapshots and \(report.removedBlobs.count) unreferenced blobs"
            )
        }
        return report
    }
}


/// 把 `VersionHistoryStore` 交给后台串行队列用的盒子（所有访问都经 `versionSnapshotQueue` 串行化）。
private final class VersionStoreBox: @unchecked Sendable {
    let store: VersionHistoryStore
    init(_ store: VersionHistoryStore) { self.store = store }
}
