import XCTest
import TRequestCore
@testable import TRequestApp

/// 本地版本历史的 App 接线：触发点（打开 / 自动保存合并 / ⌘S / 集合动作 / 删除前）、
/// 恢复后重新载入模型、撤销栈清除、GC 与统计刷新。全部在临时项目目录里跑，不弹窗、不起 GUI。
@MainActor
final class VersionHistoryAppModelTests: XCTestCase {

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
        var now: Date
        init(_ now: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
            self.now = now
        }
        func advance(_ seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
        }
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-versionhistory-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeModel(clock: TestClock, policy: VersionHistoryPolicy = .default) -> AppModel {
        let suiteName = "trequest-versionhistory-tests-\(UUID().uuidString)"
        suites.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName) ?? .standard
        let model = AppModel(preferences: defaults)
        model.versionHistoryClock = { clock.now }
        model.versionHistoryPolicy = policy
        // 单测要立刻断言快照数：自动保存快照走同步路径（生产默认走后台队列，见 captureVersionSnapshot）。
        model.versionSnapshotCapturesInBackground = false
        return model
    }

    private func createProject(_ root: URL, collections: [CollectionGroup] = []) throws {
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        for collection in collections {
            try store.save(collection: collection)
        }
    }

    private func fixedRequest(_ name: String, id: UUID = UUID()) -> APIRequest {
        APIRequest(id: id, name: name, method: .get, url: "https://example.test/\(name)")
    }

    // MARK: - 触发点

    func testOpeningProjectCreatesInitialSnapshot() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)

        XCTAssertEqual(model.versionSnapshotCount, 1)
        XCTAssertEqual(model.versionLatestSnapshotAt, clock.now)
        let snapshots = model.versionSnapshots()
        XCTAssertEqual(snapshots.count, 1)
        XCTAssertEqual(snapshots.first?.action, "打开项目")
        XCTAssertTrue(snapshots.first?.files.contains(where: { $0.path == "project.json" }) ?? false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(".trequest/versions/snapshots/\(snapshots[0].id).json").path))
    }

    func testReopeningUnchangedProjectDoesNotAddSnapshot() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let first = makeModel(clock: clock)
        first.openOrCreateProject(at: root)
        XCTAssertEqual(first.versionSnapshotCount, 1)

        clock.advance(600)
        let second = makeModel(clock: clock)
        second.openOrCreateProject(at: root)
        XCTAssertEqual(second.versionSnapshotCount, 1, "内容没变时重新打开不新增快照")
        XCTAssertEqual(second.versionSnapshots().count, 1)
    }

    func testAutosaveCoalescesWithinWindowAndCreatesNewAfterWindow() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)
        model.newRequest() // 新建请求 → 新建一条快照
        let requestID = try XCTUnwrap(model.primaryRequestID)
        let baseCount = model.versionSnapshots().count

        // 第 1 次自动保存：与上一条 action 不同 → 新建
        model.draftName = "改名一"
        clock.advance(30)
        XCTAssertTrue(model.persistDraft(announce: false))
        let afterFirst = model.versionSnapshots()
        XCTAssertEqual(afterFirst.count, baseCount + 1)
        XCTAssertEqual(afterFirst.first?.action, "自动保存")
        let autoSnapshotID = try XCTUnwrap(afterFirst.first?.id)

        // 30 秒后再改：窗口内 → 合并进同一条，不新增
        model.draftName = "改名二"
        clock.advance(30)
        XCTAssertTrue(model.persistDraft(announce: false))
        let afterCoalesce = model.versionSnapshots()
        XCTAssertEqual(afterCoalesce.count, baseCount + 1, "2 分钟窗口内自动保存不新增快照")
        XCTAssertEqual(afterCoalesce.first?.id, autoSnapshotID)
        XCTAssertEqual(afterCoalesce.first?.updatedAt, clock.now)
        let stored = try XCTUnwrap(afterCoalesce.first)
        XCTAssertEqual(model.versionSnapshotCount, afterCoalesce.count)
        XCTAssertEqual(model.versionLatestSnapshotAt, stored.displayDate)

        // 超过窗口（距该条 createdAt > 120 秒）再改：新建一条
        clock.advance(100)
        model.draftName = "改名三"
        XCTAssertTrue(model.persistDraft(announce: false))
        let afterWindow = model.versionSnapshots()
        XCTAssertEqual(afterWindow.count, baseCount + 2)
        XCTAssertEqual(afterWindow.first?.action, "自动保存")
        XCTAssertNotEqual(afterWindow.first?.id, autoSnapshotID)
        _ = requestID
    }

    func testExplicitSaveCreatesSnapshotEvenInsideCoalesceWindow() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)
        model.newRequest()

        model.draftName = "保存一"
        clock.advance(10)
        XCTAssertTrue(model.persistDraft(announce: false))
        let afterAutosave = model.versionSnapshots().count

        model.draftName = "保存二"
        clock.advance(10)
        XCTAssertTrue(model.persistDraft(announce: true))
        let afterSave = model.versionSnapshots()
        XCTAssertEqual(afterSave.count, afterAutosave + 1, "⌘S 明确动作立即新建")
        XCTAssertEqual(afterSave.first?.action, "保存请求")
    }

    func testCollectionActionsAndImportCaptureLabelledSnapshots() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)

        let before = model.versionSnapshots().count
        let outcome = model.importCurl("curl https://example.com/hello")
        if case .failed(let errors) = outcome {
            XCTFail("导入 cURL 失败：\(errors)")
        }
        let afterImport = model.versionSnapshots()
        XCTAssertEqual(afterImport.count, before + 1)
        XCTAssertEqual(afterImport.first?.action, "导入 cURL")

        // applyCollectionChange 的任意明确动作名都记进快照 action
        let renamed = model.applyCollectionChange(named: "修改集合设置") { collections in
            guard !collections.isEmpty else { return false }
            collections[0].name = "改过名的集合"
            return true
        }
        XCTAssertTrue(renamed)
        XCTAssertEqual(model.versionSnapshots().first?.action, "修改集合设置")
    }

    func testDeleteRequestsCapturesBeforeAndAfterAndRestoreBringsRequestBack() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)
        model.newRequest()
        model.draftName = "要删的请求"
        XCTAssertTrue(model.persistDraft(announce: true))
        let requestID = try XCTUnwrap(model.primaryRequestID)
        let snapshotBeforeDelete = try XCTUnwrap(model.versionSnapshots().first)

        clock.advance(5)
        XCTAssertTrue(model.deleteRequests(ids: [requestID]))
        XCTAssertNil(model.primaryRequestID)
        let afterDelete = model.versionSnapshots()
        XCTAssertEqual(afterDelete.first?.action, "删除请求")
        XCTAssertTrue(model.collections.allSatisfy { $0.flattenedRequests().isEmpty })

        // 恢复到删除前那条快照：请求回来、模型刷新、并抓「恢复前」「恢复」两条
        clock.advance(5)
        XCTAssertTrue(model.restoreVersionSnapshot(id: snapshotBeforeDelete.id))
        let restoredRequest = model.collections.flatMap { $0.flattenedRequests() }.map { $0.request }
        XCTAssertEqual(restoredRequest.map(\.name), ["要删的请求"])
        XCTAssertEqual(restoredRequest.map(\.id), [requestID])
        let actions = model.versionSnapshots().map(\.action)
        XCTAssertEqual(actions.first, "恢复")
        // 恢复前的那条快照（「删除请求」）还在：内容与最近一条一致时不重复抓「恢复前」
        XCTAssertTrue(actions.contains("删除请求"))
        XCTAssertEqual(model.versionSnapshotCount, model.versionSnapshots().count)
        _ = clock
    }

    func testRestoreWholeProjectReloadsModelAndSelectionFallsBackSafely() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)
        model.newRequest()
        model.draftName = "请求 A"
        XCTAssertTrue(model.persistDraft(announce: true))
        let snapshotWithOnlyA = try XCTUnwrap(model.versionSnapshots().first)
        let idA = try XCTUnwrap(model.primaryRequestID)

        clock.advance(5)
        model.newRequest()
        XCTAssertEqual(model.collections.flatMap { $0.flattenedRequests() }.count, 2)
        XCTAssertNotEqual(model.primaryRequestID, idA)

        clock.advance(5)
        XCTAssertTrue(model.restoreVersionSnapshot(id: snapshotWithOnlyA.id))
        let requests = model.collections.flatMap { $0.flattenedRequests() }.map { $0.request }
        XCTAssertEqual(requests.map(\.name), ["请求 A"])
        XCTAssertEqual(model.primaryRequestID, idA, "原主项还在就选回去")
        XCTAssertTrue(model.message?.contains("已恢复") ?? false, "message: \(model.message ?? "nil")")
    }

    func testRestoreSingleFileKeepsOtherCollections() throws {
        let root = makeTemporaryDirectory()
        let collectionA = CollectionGroup(name: "A1", items: [.request(fixedRequest("a"))])
        let collectionB = CollectionGroup(name: "B1", items: [.request(fixedRequest("b"))])
        try createProject(root, collections: [collectionA, collectionB])
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)
        let snapshot = try XCTUnwrap(model.versionSnapshots().first)

        XCTAssertTrue(model.applyCollectionChange(named: "改 A") { collections in
            guard let index = collections.firstIndex(where: { $0.id == collectionA.id }) else { return false }
            collections[index].name = "A2"
            return true
        })
        XCTAssertTrue(model.applyCollectionChange(named: "改 B") { collections in
            guard let index = collections.firstIndex(where: { $0.id == collectionB.id }) else { return false }
            collections[index].name = "B2"
            return true
        })

        let pathA = "collections/\(collectionA.id.uuidString).json"
        XCTAssertTrue(model.restoreVersionSnapshot(id: snapshot.id, paths: [pathA]))
        let names = Dictionary(uniqueKeysWithValues: model.collections.map { ($0.id, $0.name) })
        XCTAssertEqual(names[collectionA.id], "A1")
        XCTAssertEqual(names[collectionB.id], "B2", "只恢复选中的文件，其它文件不动")
        let fileB = try String(contentsOf: root.appendingPathComponent("collections/\(collectionB.id.uuidString).json"), encoding: .utf8)
        XCTAssertTrue(fileB.contains("B2"))
    }

    func testSnapshotCaptureDoesNotTouchUndoStackAndRestoreClearsIt() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)
        XCTAssertFalse(model.canUndo)

        model.newRequest()
        XCTAssertTrue(model.canUndo)
        let undoTitleBefore = model.undoMenuTitle
        let snapshotBeforeEdit = try XCTUnwrap(model.versionSnapshots().first)

        // 自动保存会抓快照，但不碰撤销栈
        model.draftName = "改个名"
        clock.advance(10)
        XCTAssertTrue(model.persistDraft(announce: false))
        XCTAssertTrue(model.canUndo)
        XCTAssertEqual(model.undoMenuTitle, undoTitleBefore, "抓版本快照不写进撤销栈")

        // 恢复快照会重新载入项目 → 撤销栈清空
        clock.advance(10)
        XCTAssertTrue(model.restoreVersionSnapshot(id: snapshotBeforeEdit.id))
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.canRedo)
    }

    func testRestoreUnknownSnapshotFailsWithMessage() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)
        model.newRequest()
        let collectionNamesBefore = model.collections.map(\.name)

        XCTAssertFalse(model.restoreVersionSnapshot(id: "no-such-snapshot"))
        XCTAssertTrue(model.message?.contains("恢复失败") ?? false, "message: \(model.message ?? "nil")")
        XCTAssertEqual(model.collections.map(\.name), collectionNamesBefore)
    }

    func testNoProjectDoesNotCaptureOrRestore() {
        let clock = TestClock()
        let model = makeModel(clock: clock)
        XCTAssertNil(model.captureVersionSnapshot(action: "自动保存"))
        XCTAssertEqual(model.versionSnapshotCount, 0)
        XCTAssertNil(model.versionLatestSnapshotAt)
        XCTAssertTrue(model.versionSnapshots().isEmpty)
        XCTAssertFalse(model.restoreVersionSnapshot(id: "anything"))
        XCTAssertTrue(model.message?.contains("请先新建或打开一个项目") ?? false)
        XCTAssertNil(model.runVersionGarbageCollection())
    }

    func testGarbageCollectionAndSummaryRefresh() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        var policy = VersionHistoryPolicy.default
        policy.maxSnapshots = 3
        policy.minRetainedSnapshots = 2
        let clock = TestClock()
        let model = makeModel(clock: clock, policy: policy)
        model.openOrCreateProject(at: root)
        for index in 0..<4 {
            clock.advance(10)
            model.newRequest()
            model.draftName = "请求 \(index)"
            XCTAssertTrue(model.persistDraft(announce: true))
        }
        let snapshots = model.versionSnapshots()
        XCTAssertEqual(snapshots.count, 3, "超过 maxSnapshots 自动清理到上限")
        XCTAssertEqual(model.versionSnapshotCount, 3)

        let report = model.runVersionGarbageCollection()
        XCTAssertNotNil(report)
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.versionSnapshotCount, model.versionSnapshots().count)
    }

    func testEnvironmentAddEditAndDeleteCaptureSnapshots() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: root)
        let base = model.versionSnapshots().count

        let envID = try XCTUnwrap(model.addEnvironment(named: "测试环境"))
        XCTAssertEqual(model.versionSnapshots().first?.action, "新建环境")
        XCTAssertEqual(model.versionSnapshots().count, base + 1)

        clock.advance(5)
        model.setEnvironmentVariables(id: envID, [KeyValueItem(key: "host", value: "a")])
        model.flushEnvironmentSaves()
        XCTAssertEqual(model.versionSnapshots().first?.action, "修改环境")
        let afterEdit = model.versionSnapshots().count
        XCTAssertEqual(afterEdit, base + 2)

        // 同一合并窗口内再改一次环境：合并，不新增
        clock.advance(5)
        model.setEnvironmentVariables(id: envID, [KeyValueItem(key: "host", value: "b")])
        model.flushEnvironmentSaves()
        XCTAssertEqual(model.versionSnapshots().count, afterEdit, "环境自动保存也走合并窗口")

        clock.advance(200)
        XCTAssertTrue(model.deleteEnvironment(id: envID))
        let actions = model.versionSnapshots().map(\.action)
        XCTAssertEqual(actions.first, "删除环境")
        // 删除前状态已被上一条「修改环境」快照覆盖（内容一致不重复抓「删除前」）
        XCTAssertTrue(actions.contains("修改环境"))
        XCTAssertEqual(model.environments.count, 0)
    }

    func testProjectSwitchRebindsVersionStoreAndClearsState() throws {
        let rootA = makeTemporaryDirectory()
        let rootB = makeTemporaryDirectory()
        try createProject(rootA)
        try createProject(rootB)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.openOrCreateProject(at: rootA)
        let countA = model.versionSnapshotCount
        XCTAssertEqual(countA, 1)

        clock.advance(60)
        model.openOrCreateProject(at: rootB)
        XCTAssertEqual(model.versionSnapshotCount, 1)
        XCTAssertEqual(model.versionSnapshots().count, 1)
        XCTAssertEqual(model.versionStore?.projectRootURL.standardizedFileURL, rootB.standardizedFileURL)
    }

    // MARK: - 后台快照（自动保存不阻塞主线程）

    /// 生产默认：自动保存类快照（`coalescable`）丢后台队列，`persistDraft(announce:false)` 立刻返回；
    /// 后台完成后回主线程刷新 `versionSnapshotCount` / `versionSnapshots()`。
    func testAutosaveSnapshotRunsInBackgroundAndRefreshesSummary() async throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.versionSnapshotCapturesInBackground = true
        model.openOrCreateProject(at: root)
        model.newRequest()
        let baseCount = model.versionSnapshots().count

        model.draftName = "后台改名"
        clock.advance(30)
        XCTAssertTrue(model.persistDraft(announce: false))

        let deadline = Date().addingTimeInterval(3)
        while model.versionSnapshots().count == baseCount && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let after = model.versionSnapshots()
        XCTAssertEqual(after.count, baseCount + 1, "后台队列应把自动保存快照写完")
        XCTAssertEqual(after.first?.action, "自动保存")
        XCTAssertEqual(model.versionSnapshotCount, after.count, "完成后主线程刷新快照计数")
    }

    /// 显式动作（⌘S 保存请求）即使开了后台模式也同步拿到快照（与后台任务经同一串行队列互斥）。
    func testExplicitSaveSnapshotStaysSynchronousInBackgroundMode() throws {
        let root = makeTemporaryDirectory()
        try createProject(root)
        let clock = TestClock()
        let model = makeModel(clock: clock)
        model.versionSnapshotCapturesInBackground = true
        model.openOrCreateProject(at: root)
        model.newRequest()
        let baseCount = model.versionSnapshots().count

        model.draftName = "显式保存"
        clock.advance(10)
        XCTAssertTrue(model.persistDraft(announce: true))
        let after = model.versionSnapshots()
        XCTAssertEqual(after.count, baseCount + 1, "显式保存的快照同步落盘")
        XCTAssertEqual(after.first?.action, "保存请求")
        XCTAssertEqual(model.versionSnapshotCount, after.count)
    }
}
