import Foundation

/// 工作区快照：集合树 + 侧栏选中状态（撤销 / 重做恢复的最小单元）。
public struct WorkspaceSnapshot: Equatable, Sendable {
    public var collections: [CollectionGroup]
    public var selectedRequestIDs: Set<UUID>
    public var primaryRequestID: UUID?

    public init(
        collections: [CollectionGroup],
        selectedRequestIDs: Set<UUID> = [],
        primaryRequestID: UUID? = nil
    ) {
        self.collections = collections
        self.selectedRequestIDs = selectedRequestIDs
        self.primaryRequestID = primaryRequestID
    }
}

/// 基于 Foundation `UndoManager` 的快照式撤销历史（纯逻辑，不碰界面和磁盘）。
///
/// 用法：结构变更**成功后**，把变更前的 `WorkspaceSnapshot` 交给 `record(_:actionName:)`；
/// 撤销时 `UndoManager` 回调 `restore`，把快照写回状态；重做靠回调里再次登记的反向快照完成。
/// 写盘、刷新界面由 `restore` 回调的实现负责。
public final class WorkspaceUndoHistory {
    /// 撤销栈上限（步）。每步是一份 `WorkspaceSnapshot`（collections 数组，COW 共享未改部分），
    /// 不设上限时长会话 + 大集合会线性增长（`docs/MEMORY.md` §3.4 W5）；超出后 `UndoManager` 丢最旧的。
    public static let maxUndoLevels = 50

    public let undoManager: UndoManager
    private let currentProvider: () -> WorkspaceSnapshot
    private let restoreHandler: (WorkspaceSnapshot) -> Void

    public init(
        undoManager: UndoManager = UndoManager(),
        current: @escaping () -> WorkspaceSnapshot,
        restore: @escaping (WorkspaceSnapshot) -> Void
    ) {
        self.undoManager = undoManager
        self.currentProvider = current
        self.restoreHandler = restore
        // 不走 runloop 自动分组：每次 record 显式成组，保证「一次操作 = 一步撤销」。
        undoManager.groupsByEvent = false
        // 撤销栈上限（W5）：超出后最旧的一步被丢掉。
        undoManager.levelsOfUndo = Self.maxUndoLevels
    }

    public var canUndo: Bool { undoManager.canUndo }
    public var canRedo: Bool { undoManager.canRedo }
    /// 下一步可撤销的动作名（没有可撤销时为空串）。
    public var undoActionName: String { undoManager.undoActionName }
    public var redoActionName: String { undoManager.redoActionName }

    /// 登记一步可撤销操作：`snapshot` 是操作**之前**的状态。
    public func record(_ snapshot: WorkspaceSnapshot, actionName: String) {
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { target in
            target.performRestore(snapshot, actionName: actionName)
        }
        undoManager.setActionName(actionName)
        undoManager.endUndoGrouping()
    }

    public func undo() {
        guard undoManager.canUndo else { return }
        undoManager.undo()
    }

    public func redo() {
        guard undoManager.canRedo else { return }
        undoManager.redo()
    }

    public func removeAllActions() {
        undoManager.removeAllActions()
    }

    private func performRestore(_ snapshot: WorkspaceSnapshot, actionName: String) {
        // 撤销过程中登记的反向操作由 UndoManager 自动放进重做栈（重做时则回到撤销栈）。
        let inverse = currentProvider()
        undoManager.registerUndo(withTarget: self) { target in
            target.performRestore(inverse, actionName: actionName)
        }
        undoManager.setActionName(actionName)
        restoreHandler(snapshot)
    }
}
