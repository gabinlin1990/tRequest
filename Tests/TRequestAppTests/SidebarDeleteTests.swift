import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// 侧栏删除集合 / 删除分组：菜单项与确认文案（纯逻辑，双语）、确认弹窗状态机（不直接删）、
/// 删除落盘（集合文件移除 / 分组递归摘除）、撤销 / 重做恢复集合文件、版本快照「删除集合前 / 删除分组前」、
/// 选区 / 草稿 / 折叠 / 行内改名善后、不存在 id 容错、空集合。全部临时项目目录，不弹窗、不起 GUI。
@MainActor
final class SidebarDeleteTests: XCTestCase {

    private var suites: [String] = []

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        for name in suites {
            UserDefaults().removePersistentDomain(forName: name)
        }
        suites = []
        super.tearDown()
    }

    // MARK: - 辅助

    private final class TestClock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(_ seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
        }
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-sidebar-delete-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeModel(clock: TestClock = TestClock()) -> AppModel {
        let suiteName = "trequest-sidebar-delete-tests-\(UUID().uuidString)"
        suites.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let model = AppModel(preferences: defaults)
        model.versionHistoryClock = { clock.now }
        model.versionSnapshotCapturesInBackground = false
        return model
    }

    private func createProject(_ root: URL, collections: [CollectionGroup]) throws {
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        for collection in collections {
            try store.save(collection: collection)
        }
    }

    private func fixedRequest(_ name: String, id: UUID = UUID()) -> APIRequest {
        APIRequest(id: id, name: name, method: .get, url: "https://example.test/\(name)")
    }

    private func group(_ name: String, id: UUID = UUID(), _ items: [CollectionItem]) -> CollectionGroup {
        CollectionGroup(id: id, name: name, items: items)
    }

    private func collectionFile(_ root: URL, id: UUID) -> URL {
        root.appendingPathComponent("collections/\(id.uuidString).json")
    }

    private func diskCollections(_ root: URL) throws -> [String] {
        var store = try ProjectStore.loadProject(at: root)
        return store.listCollections().map(\.name)
    }

    // MARK: - 纯逻辑：菜单 / 标题 / 确认文案

    func testDeleteActionsAppearLastWithDividerAndTitles() {
        let collectionActions = SidebarActions.moreMenuActions(for: .collection)
        XCTAssertEqual(collectionActions.last, .deleteCollection, "删除集合放最后")
        XCTAssertTrue(collectionActions.contains(.deleteCollection))
        XCTAssertTrue(SidebarActions.showsDivider(before: .deleteCollection, in: .collection), "删除项前有分隔线")
        XCTAssertEqual(collectionActions.filter { $0 == .deleteCollection }.count, 1)

        let groupActions = SidebarActions.moreMenuActions(for: .group)
        XCTAssertEqual(groupActions.last, .deleteGroup, "删除分组放最后")
        XCTAssertTrue(groupActions.contains(.deleteGroup))
        XCTAssertTrue(SidebarActions.showsDivider(before: .deleteGroup, in: .group))
        XCTAssertFalse(SidebarActions.showsDivider(before: .deleteGroup, in: .collection), "分组删除分隔线只属于分组菜单")

        XCTAssertEqual(SidebarActions.title(for: .deleteCollection, kind: .collection), "删除集合…")
        XCTAssertEqual(SidebarActions.title(for: .deleteGroup, kind: .group), "删除分组…")
        XCTAssertNil(SidebarActions.shortcutHint(for: .deleteCollection), "破坏性操作不给快捷键提示")
        XCTAssertNil(SidebarActions.shortcutHint(for: .deleteGroup))
        XCTAssertEqual(SidebarActions.menuTitle(for: .deleteCollection, kind: .collection), "删除集合…")
        XCTAssertEqual(SidebarActions.menuTitle(for: .deleteGroup, kind: .group), "删除分组…")

        // 请求行菜单不受影响（最后仍是删除请求）
        XCTAssertEqual(SidebarActions.moreMenuActions(for: .request).last, .delete)
    }

    func testDeleteActionEnglishTitlesHaveNoCJK() {
        L10n.setLanguageOverride(.english)
        let cjk = CharacterSet(charactersIn: Unicode.Scalar(0x4E00)!...Unicode.Scalar(0x9FFF)!)
        XCTAssertEqual(SidebarActions.title(for: .deleteCollection, kind: .collection), "Delete Collection…")
        XCTAssertEqual(SidebarActions.title(for: .deleteGroup, kind: .group), "Delete Group…")
        for kind in [SidebarItemKind.collection, .group, .request, .project] {
            for action in [SidebarAction.deleteCollection, .deleteGroup] {
                XCTAssertNil(SidebarActions.menuTitle(for: action, kind: kind).rangeOfCharacter(from: cjk))
            }
        }
    }

    func testDeleteConfirmationCopyChineseCountsAndUndoNote() {
        let collectionID = UUID()
        let confirmation = SidebarActions.deleteCollectionConfirmation(
            collectionID: collectionID, name: "用户接口", requestCount: 3, groupCount: 2
        )
        XCTAssertEqual(confirmation.target, .collection(collectionID))
        XCTAssertEqual(confirmation.title, "删除集合「用户接口」？")
        XCTAssertEqual(confirmation.confirmTitle, "删除")
        XCTAssertEqual(confirmation.cancelTitle, "取消")
        XCTAssertTrue(confirmation.message.contains("用户接口"), confirmation.message)
        XCTAssertTrue(confirmation.message.contains("3 个请求"), confirmation.message)
        XCTAssertTrue(confirmation.message.contains("2 个子分组"), confirmation.message)
        XCTAssertTrue(confirmation.message.contains("撤销"), "确认文案写明可撤销：\(confirmation.message)")
        XCTAssertTrue(confirmation.message.contains("版本快照"), "确认文案写明删除前存版本快照：\(confirmation.message)")

        let groupID = UUID(), ownerID = UUID()
        let groupConfirmation = SidebarActions.deleteGroupConfirmation(
            groupID: groupID, collectionID: ownerID, name: "登录", requestCount: 9, groupCount: 1
        )
        XCTAssertEqual(groupConfirmation.target, .group(groupID, collectionID: ownerID))
        XCTAssertEqual(groupConfirmation.title, "删除分组「登录」？")
        XCTAssertTrue(groupConfirmation.message.contains("9 个请求"), groupConfirmation.message)
        XCTAssertTrue(groupConfirmation.message.contains("1 个子分组"), groupConfirmation.message)
        XCTAssertTrue(groupConfirmation.message.contains("撤销"))
    }

    func testDeleteConfirmationCopyEnglishHasNoCJK() {
        L10n.setLanguageOverride(.english)
        let cjk = CharacterSet(charactersIn: Unicode.Scalar(0x4E00)!...Unicode.Scalar(0x9FFF)!)
        let collection = SidebarActions.deleteCollectionConfirmation(
            collectionID: UUID(), name: "Users", requestCount: 3, groupCount: 1
        )
        let group = SidebarActions.deleteGroupConfirmation(
            groupID: UUID(), collectionID: UUID(), name: "Auth", requestCount: 2, groupCount: 0
        )
        for confirmation in [collection, group] {
            for text in [confirmation.title, confirmation.message, confirmation.confirmTitle, confirmation.cancelTitle] {
                XCTAssertNil(text.rangeOfCharacter(from: cjk), "英文文案里不能有中文：\(text)")
                XCTAssertFalse(text.isEmpty)
            }
        }
        XCTAssertEqual(collection.title, "Delete Collection “Users”?")
        XCTAssertEqual(collection.confirmTitle, "Delete")
        XCTAssertEqual(collection.cancelTitle, "Cancel")
        XCTAssertTrue(collection.message.contains("3 request(s)"), collection.message)
        XCTAssertTrue(collection.message.contains("undo"), collection.message)
        XCTAssertEqual(group.title, "Delete Group “Auth”?")
    }

    // MARK: - AppModel：确认弹窗状态机

    func testRequestSidebarDeletionBuildsCountsAndDoesNotDeleteUntilConfirmed() throws {
        let root = makeTemporaryDirectory()
        let a1 = fixedRequest("a1")
        let g1 = fixedRequest("g1")
        let h1 = fixedRequest("h1")
        let nested = group("H", [.request(h1)])
        let gGroup = group("G", [.request(g1), .group(nested)])
        let collectionA = CollectionGroup(name: "A", items: [.request(a1), .group(gGroup)])
        let collectionB = CollectionGroup(name: "B", items: [.request(fixedRequest("b1"))])
        try createProject(root, collections: [collectionA, collectionB])
        let model = makeModel()
        model.openOrCreateProject(at: root)

        // 集合确认：3 个请求（a1/g1/h1）、2 个子分组（G/H）
        XCTAssertTrue(model.requestSidebarDeletion(.collection(collectionA.id)))
        let pendingCollection = try XCTUnwrap(model.pendingSidebarDeletion)
        XCTAssertEqual(pendingCollection.target, .collection(collectionA.id))
        XCTAssertEqual(pendingCollection.title, "删除集合「A」？")
        XCTAssertTrue(pendingCollection.message.contains("3 个请求"), pendingCollection.message)
        XCTAssertTrue(pendingCollection.message.contains("2 个子分组"), pendingCollection.message)
        XCTAssertEqual(model.collections.count, 2, "只弹确认，还没删")
        XCTAssertTrue(FileManager.default.fileExists(atPath: collectionFile(root, id: collectionA.id).path))

        // 取消：弹窗清空、什么都不删
        model.cancelPendingSidebarDeletion()
        XCTAssertNil(model.pendingSidebarDeletion)
        XCTAssertEqual(model.collections.count, 2)

        // 分组确认：G 下 2 个请求（g1/h1）、1 个子分组（H）
        XCTAssertTrue(model.requestSidebarDeletion(.group(gGroup.id, collectionID: collectionA.id)))
        let pendingGroup = try XCTUnwrap(model.pendingSidebarDeletion)
        XCTAssertEqual(pendingGroup.target, .group(gGroup.id, collectionID: collectionA.id))
        XCTAssertEqual(pendingGroup.title, "删除分组「G」？")
        XCTAssertTrue(pendingGroup.message.contains("2 个请求"), pendingGroup.message)
        XCTAssertTrue(pendingGroup.message.contains("1 个子分组"), pendingGroup.message)

        // 不存在 / 不适用目标：不设 pending
        model.cancelPendingSidebarDeletion()
        XCTAssertFalse(model.requestSidebarDeletion(.collection(UUID())))
        XCTAssertFalse(model.requestSidebarDeletion(.group(UUID(), collectionID: collectionA.id)))
        XCTAssertFalse(model.requestSidebarDeletion(.group(gGroup.id, collectionID: UUID())))
        XCTAssertFalse(model.requestSidebarDeletion(.project))
        XCTAssertNil(model.pendingSidebarDeletion)
    }

    func testPerformSidebarActionDeleteRequestsConfirmationThenConfirmDeletes() throws {
        let root = makeTemporaryDirectory()
        let collectionA = CollectionGroup(name: "A", items: [.request(fixedRequest("a1"))])
        let collectionB = CollectionGroup(name: "B", items: [.request(fixedRequest("b1"))])
        try createProject(root, collections: [collectionA, collectionB])
        let model = makeModel()
        model.openOrCreateProject(at: root)

        // 菜单动作（⋯ / 右键）不直接删，只挂确认
        XCTAssertTrue(model.performSidebarAction(.deleteCollection, target: .collection(collectionA.id)))
        XCTAssertNotNil(model.pendingSidebarDeletion)
        XCTAssertEqual(model.collections.map(\.name), ["A", "B"], "确认前集合还在")

        // 确认后真正删除
        XCTAssertTrue(model.confirmPendingSidebarDeletion())
        XCTAssertNil(model.pendingSidebarDeletion, "确认后弹窗清空")
        XCTAssertEqual(model.collections.map(\.name), ["B"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: collectionFile(root, id: collectionA.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: collectionFile(root, id: collectionB.id).path))
        XCTAssertEqual(model.message, "已删除集合「A」")
        XCTAssertEqual(model.undoMenuTitle, "撤销删除集合", "撤销动作名「删除集合」")
        XCTAssertEqual(try diskCollections(root), ["B"], "重开项目不会把删掉的集合读回来")

        // 再确认一次：pending 已清空，返回 false 且不改动
        XCTAssertFalse(model.confirmPendingSidebarDeletion())
        XCTAssertEqual(model.collections.map(\.name), ["B"])

        // 不存在的集合：动作返回 false，不挂弹窗
        XCTAssertFalse(model.performSidebarAction(.deleteCollection, target: .collection(UUID())))
        XCTAssertNil(model.pendingSidebarDeletion)
    }

    func testConfirmPendingGroupDeletionFromSidebarAction() throws {
        let root = makeTemporaryDirectory()
        let g = group("G", [.request(fixedRequest("g1"))])
        let collection = CollectionGroup(name: "A", items: [.group(g), .request(fixedRequest("a1"))])
        try createProject(root, collections: [collection])
        let model = makeModel()
        model.openOrCreateProject(at: root)

        XCTAssertTrue(model.performSidebarAction(.deleteGroup, target: .group(g.id, collectionID: collection.id)))
        XCTAssertNotNil(model.pendingSidebarDeletion)
        XCTAssertEqual(model.collections[0].items.count, 2, "确认前分组还在")

        XCTAssertTrue(model.confirmPendingSidebarDeletion())
        XCTAssertNil(model.pendingSidebarDeletion)
        XCTAssertNil(model.collections[0].group(withID: g.id))
        XCTAssertEqual(model.collections[0].items.compactMap { $0.request?.name }, ["a1"])
        XCTAssertEqual(model.message, "已删除分组「G」")
        XCTAssertEqual(model.undoMenuTitle, "撤销删除分组")
    }

    // MARK: - 删除集合：落盘 / 撤销 / 版本快照 / 选区

    func testDeleteCollectionRemovesFileAndUndoRedoRestoresIt() throws {
        let root = makeTemporaryDirectory()
        let collectionA = CollectionGroup(name: "A", items: [.request(fixedRequest("a1"))])
        let collectionB = CollectionGroup(name: "B", items: [.request(fixedRequest("b1"))])
        try createProject(root, collections: [collectionA, collectionB])
        let model = makeModel()
        model.openOrCreateProject(at: root)
        let fileA = collectionFile(root, id: collectionA.id)
        let fileB = collectionFile(root, id: collectionB.id)
        let bBytesBefore = try Data(contentsOf: fileB)

        XCTAssertTrue(model.deleteCollection(id: collectionA.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileA.path), "集合文件被删")
        XCTAssertEqual(try Data(contentsOf: fileB), bBytesBefore, "其它集合文件字节不变")
        XCTAssertEqual(model.collections.map(\.name), ["B"])

        // ⌘Z 撤销：按撤销快照写回集合文件，集合回来
        model.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path), "撤销恢复被删集合文件")
        XCTAssertEqual(model.collections.map(\.name), ["A", "B"])
        XCTAssertEqual(try diskCollections(root), ["A", "B"])
        XCTAssertEqual(model.undoMenuTitle, "撤销", "撤销后栈清空（无可撤销动作）")
        XCTAssertEqual(model.redoMenuTitle, "重做删除集合")

        // ⇧⌘Z 重做：集合文件再次删掉，重开项目只剩 B
        model.redo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertEqual(model.collections.map(\.name), ["B"])
        XCTAssertEqual(try diskCollections(root), ["B"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".trequest/versions").path),
                      "不碰 .trequest/versions")
        XCTAssertFalse(model.versionSnapshots().isEmpty)
    }

    func testDeleteCollectionCapturesBeforeSnapshotWhenStateDiffersFromLastSnapshot() throws {
        let root = makeTemporaryDirectory()
        let a1 = fixedRequest("a1")
        let collectionA = CollectionGroup(name: "A", items: [.request(a1)])
        try createProject(root, collections: [collectionA])
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)
        let snapshotsAfterOpen = model.versionSnapshots().count

        // 制造「上次快照之后还有未入快照的磁盘改动」（模拟外部改动 / 后台落盘）——删除前必须先补一条「删除集合前」
        var editedOnDisk = collectionA
        editedOnDisk.name = "A（待删）"
        try ProjectStore.loadProject(at: root).save(collection: editedOnDisk)
        clock.advance(5)
        XCTAssertTrue(model.deleteCollection(id: collectionA.id))

        let snapshots = model.versionSnapshots()
        let actions = snapshots.map(\.action)
        XCTAssertEqual(actions.first, "删除集合", "删除动作本身抓「删除集合」快照")
        XCTAssertTrue(actions.contains("删除集合前"), "删除前抓一条「删除集合前」：\(actions)")
        let before = try XCTUnwrap(snapshots.first { $0.action == "删除集合前" })
        XCTAssertTrue(before.files.contains { $0.path == "collections/\(collectionA.id.uuidString).json" },
                      "「删除集合前」快照里有被删集合的文件：\(before.files.map(\.path))")
        let after = try XCTUnwrap(snapshots.first { $0.action == "删除集合" })
        XCTAssertFalse(after.files.contains { $0.path == "collections/\(collectionA.id.uuidString).json" },
                       "「删除集合」快照里集合文件已不在")
        XCTAssertGreaterThan(snapshots.count, snapshotsAfterOpen)

        // 用版本快照整项目恢复也能把集合找回来
        let beforeDeleteLatest = before
        XCTAssertTrue(model.restoreVersionSnapshot(id: beforeDeleteLatest.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: collectionFile(root, id: collectionA.id).path))
        XCTAssertEqual(model.collections.map(\.name), ["A（待删）"])
    }

    func testDeleteCollectionSelectionFallsToSurvivingRequestAndDraftReloads() throws {
        let root = makeTemporaryDirectory()
        let a1 = fixedRequest("a1")
        let b1 = fixedRequest("b1")
        let collectionA = CollectionGroup(name: "A", items: [.request(a1)])
        let collectionB = CollectionGroup(name: "B", items: [.request(b1)])
        try createProject(root, collections: [collectionA, collectionB])
        let model = makeModel()
        model.openOrCreateProject(at: root)
        XCTAssertEqual(model.primaryRequestID, a1.id, "打开项目默认选第一条请求")

        XCTAssertTrue(model.deleteCollection(id: collectionA.id))
        XCTAssertEqual(model.selectedRequestIDs, [b1.id], "选区挪到幸存集合的第一条请求")
        XCTAssertEqual(model.primaryRequestID, b1.id)
        XCTAssertEqual(model.draftID, b1.id)
        XCTAssertEqual(model.draftName, "b1")

        // 删掉最后一个集合：没有请求了 → 选区 / 主项清空、草稿重置、不崩
        XCTAssertTrue(model.deleteCollection(id: collectionB.id))
        XCTAssertTrue(model.collections.isEmpty)
        XCTAssertTrue(model.selectedRequestIDs.isEmpty)
        XCTAssertNil(model.primaryRequestID)
        XCTAssertNotEqual(model.draftID, b1.id, "主项没了 → resetDraft")
        XCTAssertEqual(model.message, "已删除集合「B」")
        // 空项目下撤销仍可恢复
        model.undo()
        XCTAssertEqual(model.collections.map(\.name), ["B"])
    }

    func testDeleteCollectionEmptyAndUnknownAreHandled() throws {
        let root = makeTemporaryDirectory()
        let empty = CollectionGroup(name: "空集合")
        try createProject(root, collections: [empty])
        let model = makeModel()
        model.openOrCreateProject(at: root)

        XCTAssertFalse(model.deleteCollection(id: UUID()), "不存在的集合返回 false 不改动")
        XCTAssertEqual(model.collections.map(\.name), ["空集合"])
        XCTAssertTrue(model.deleteCollection(id: empty.id), "空集合也能删")
        XCTAssertTrue(model.collections.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: collectionFile(root, id: empty.id).path))
        XCTAssertEqual(model.message, "已删除集合「空集合」")
    }

    func testDeleteCollectionWithoutProjectReturnsFalseWithMessage() {
        let model = makeModel()
        XCTAssertFalse(model.deleteCollection(id: UUID()))
        XCTAssertEqual(model.message, "请先新建或打开一个项目")
        XCTAssertFalse(model.deleteGroup(id: UUID(), inCollection: UUID()))
    }

    // MARK: - 删除分组：递归 / 落盘 / 撤销 / 善后

    func testDeleteGroupRemovesNestedSubtreePersistsAndUndoRedo() throws {
        let root = makeTemporaryDirectory()
        let a1 = fixedRequest("a1")
        let g1 = fixedRequest("g1")
        let h1 = fixedRequest("h1")
        let a2 = fixedRequest("a2")
        let nested = group("H", [.request(h1)])
        let gGroup = group("G", [.request(g1), .group(nested)])
        let keepGroup = group("K", [.request(fixedRequest("k1"))])
        let collectionA = CollectionGroup(name: "A", items: [.request(a1), .group(gGroup), .group(keepGroup), .request(a2)])
        let collectionB = CollectionGroup(name: "B", items: [.request(fixedRequest("b1"))])
        try createProject(root, collections: [collectionA, collectionB])
        let model = makeModel()
        model.openOrCreateProject(at: root)
        let fileB = collectionFile(root, id: collectionB.id)
        let bBytesBefore = try Data(contentsOf: fileB)

        XCTAssertTrue(model.deleteGroup(id: gGroup.id, inCollection: collectionA.id))
        let updatedA = try XCTUnwrap(model.collections.first { $0.id == collectionA.id })
        XCTAssertNil(updatedA.group(withID: gGroup.id))
        XCTAssertNil(updatedA.group(withID: nested.id), "嵌套子分组一起删掉")
        XCTAssertNil(updatedA.request(withID: g1.id))
        XCTAssertNil(updatedA.request(withID: h1.id))
        XCTAssertEqual(updatedA.flattenedRequests().map(\.request.name), ["a1", "k1", "a2"])
        XCTAssertNotNil(updatedA.group(withID: keepGroup.id), "兄弟分组不受影响")
        XCTAssertEqual(model.message, "已删除分组「G」")
        XCTAssertEqual(model.undoMenuTitle, "撤销删除分组")
        // 落盘：重开项目里分组也没了；其它集合字节不变
        XCTAssertEqual(try diskCollections(root), ["A", "B"])
        var reloading = try ProjectStore.loadProject(at: root)
        let diskA = try XCTUnwrap(reloading.listCollections().first { $0.name == "A" })
        XCTAssertNil(diskA.group(withID: gGroup.id))
        XCTAssertNil(diskA.group(withID: nested.id))
        XCTAssertEqual(diskA.flattenedRequests().map(\.request.name), ["a1", "k1", "a2"])
        XCTAssertEqual(try Data(contentsOf: fileB), bBytesBefore)
        // 版本快照动作名「删除分组」
        XCTAssertEqual(model.versionSnapshots().first?.action, "删除分组")

        // 撤销：分组 + 嵌套子分组 + 请求全部回来
        model.undo()
        let restoredA = try XCTUnwrap(model.collections.first { $0.id == collectionA.id })
        XCTAssertEqual(restoredA.group(withID: gGroup.id)?.name, "G")
        XCTAssertEqual(restoredA.group(withID: gGroup.id)?.group(withID: nested.id)?.name, "H")
        XCTAssertNotNil(restoredA.request(withID: g1.id))
        XCTAssertNotNil(restoredA.request(withID: h1.id))
        XCTAssertEqual(restoredA.flattenedRequests().count, 5)

        // 重做：再次删掉
        model.redo()
        let redoneA = try XCTUnwrap(model.collections.first { $0.id == collectionA.id })
        XCTAssertNil(redoneA.group(withID: gGroup.id))
        XCTAssertEqual(redoneA.flattenedRequests().map(\.request.name), ["a1", "k1", "a2"])
    }

    func testDeleteGroupCapturesBeforeSnapshotWhenStateDiffersFromLastSnapshot() throws {
        let root = makeTemporaryDirectory()
        let g = group("G", [.request(fixedRequest("g1"))])
        let collection = CollectionGroup(name: "A", items: [.request(fixedRequest("a1")), .group(g)])
        try createProject(root, collections: [collection])
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)
        let countAfterOpen = model.versionSnapshots().count

        var editedOnDisk = collection
        editedOnDisk.name = "A（待改）"   // 上次快照之后磁盘上有未入快照的改动
        try ProjectStore.loadProject(at: root).save(collection: editedOnDisk)
        clock.advance(5)
        XCTAssertTrue(model.deleteGroup(id: g.id, inCollection: collection.id))

        let actions = model.versionSnapshots().map(\.action)
        XCTAssertEqual(actions.first, "删除分组")
        XCTAssertTrue(actions.contains("删除分组前"), "删除前抓「删除分组前」：\(actions)")
        let before = try XCTUnwrap(model.versionSnapshots().first { $0.action == "删除分组前" })
        let store = try XCTUnwrap(model.versionStore)
        let savedA = try store.fileContent(snapshotID: before.id, path: "collections/\(collection.id.uuidString).json")
        XCTAssertTrue(savedA.contains(g.id.uuidString), "快照内容包含被删分组")
        XCTAssertGreaterThan(model.versionSnapshots().count, countAfterOpen)
    }

    func testDeleteGroupCleansSelectionEditingAndCollapsedState() throws {
        let root = makeTemporaryDirectory()
        let a1 = fixedRequest("a1")
        let g1 = fixedRequest("g1")
        let g2 = fixedRequest("g2")
        let a2 = fixedRequest("a2")
        let gGroup = group("G", [.request(g1), .request(g2)])
        let collection = CollectionGroup(name: "A", items: [.request(a1), .group(gGroup), .request(a2)])
        try createProject(root, collections: [collection])
        let model = makeModel()
        model.openOrCreateProject(at: root)

        model.applySelection([g1.id], primary: g1.id)
        model.editingSidebarID = gGroup.id
        model.collapsedCollectionIDs.insert(gGroup.id)
        model.collapsedCollectionIDs.insert(collection.id)

        XCTAssertTrue(model.deleteGroup(id: gGroup.id, inCollection: collection.id))
        XCTAssertEqual(model.selectedRequestIDs, [a2.id], "主项被删 → 选原位置最近的幸存请求")
        XCTAssertEqual(model.primaryRequestID, a2.id)
        XCTAssertEqual(model.draftID, a2.id)
        XCTAssertEqual(model.draftName, "a2")
        XCTAssertNil(model.editingSidebarID, "被删分组不再处于行内改名")
        XCTAssertFalse(model.collapsedCollectionIDs.contains(gGroup.id), "被删分组的折叠状态清掉")
        XCTAssertTrue(model.collapsedCollectionIDs.contains(collection.id), "集合自己的折叠状态保留")
        XCTAssertFalse(model.deleteGroup(id: gGroup.id, inCollection: collection.id), "已删过再删返回 false")
    }

    func testDeleteGroupMultiSelectionKeepsSurvivingSelectedAndIgnoresUnknownIDs() throws {
        let root = makeTemporaryDirectory()
        let a1 = fixedRequest("a1")
        let g1 = fixedRequest("g1")
        let a2 = fixedRequest("a2")
        let gGroup = group("G", [.request(g1)])
        let collection = CollectionGroup(name: "A", items: [.request(a1), .group(gGroup), .request(a2)])
        try createProject(root, collections: [collection])
        let model = makeModel()
        model.openOrCreateProject(at: root)
        model.applySelection([a1.id, g1.id, a2.id], primary: a1.id)

        XCTAssertFalse(model.deleteGroup(id: gGroup.id, inCollection: UUID()), "集合 id 不对 → false")
        XCTAssertFalse(model.deleteGroup(id: UUID(), inCollection: collection.id), "分组 id 不对 → false")
        XCTAssertEqual(model.collections.first?.items.count, 3, "容错不改动")

        XCTAssertTrue(model.deleteGroup(id: gGroup.id, inCollection: collection.id))
        XCTAssertEqual(model.selectedRequestIDs, [a1.id, a2.id], "组外选中的保留，被删组里的清掉")
        XCTAssertEqual(model.primaryRequestID, a1.id, "主项还在就保持")
        XCTAssertEqual(model.draftID, a1.id)
    }

    // MARK: - 确认弹窗英文撤销标题

    func testUndoTitlesAreEnglishWhenLanguageIsEnglish() throws {
        L10n.setLanguageOverride(.english)
        let root = makeTemporaryDirectory()
        let collection = CollectionGroup(name: "A", items: [.request(fixedRequest("a1"))])
        try createProject(root, collections: [collection])
        let model = makeModel()
        model.openOrCreateProject(at: root)
        XCTAssertTrue(model.deleteCollection(id: collection.id))
        XCTAssertEqual(model.undoMenuTitle, "Undo Delete Collection")
        XCTAssertEqual(model.redoMenuTitle, "Redo")
        XCTAssertEqual(model.message, "Deleted collection “A”")
    }
}

