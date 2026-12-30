import XCTest
@testable import TRequestCore

final class WorkspaceUndoHistoryTests: XCTestCase {

    /// 固定 id（按名字编码），保证同名请求在不同快照里相等。
    private func request(_ name: String) -> APIRequest {
        let hex = name.utf8.map { String(format: "%02X", $0) }.joined()
        let suffix = String(repeating: "0", count: max(0, 12 - hex.count)) + hex
        let id = UUID(uuidString: "00000000-0000-0000-0000-\(suffix.prefix(12))")!
        return APIRequest(id: id, name: name, method: .get, url: "https://example.com")
    }

    private static let collectionID = UUID(uuidString: "00000000-0000-0000-0000-00000000C011")!

    private func snapshot(_ names: [String]) -> WorkspaceSnapshot {
        let collection = CollectionGroup(id: Self.collectionID, name: "主集合", items: names.map { .request(request($0)) })
        return WorkspaceSnapshot(
            collections: [collection],
            selectedRequestIDs: Set(collection.items.compactMap { $0.request?.id }),
            primaryRequestID: collection.items.first?.request?.id
        )
    }

    /// 测试用状态盒：模拟 AppModel 的当前状态，history 通过闭包读写它。
    private final class Box {
        var state: WorkspaceSnapshot
        init(_ state: WorkspaceSnapshot) { self.state = state }
    }

    private func makeHistory(_ box: Box) -> WorkspaceUndoHistory {
        WorkspaceUndoHistory(
            current: { box.state },
            restore: { box.state = $0 }
        )
    }

    func testUndoRedoAcrossMultipleSteps() {
        let s0 = snapshot(["A"])
        let s1 = snapshot(["A", "B"])
        let s2 = snapshot(["A", "B", "C"])
        let box = Box(s2)
        let history = makeHistory(box)

        // 记录的是「操作之前」的状态：s0 →(新建分组) s1 →(删除请求) s2，当前是 s2
        history.record(s0, actionName: "新建分组")
        history.record(s1, actionName: "删除请求")
        XCTAssertTrue(history.canUndo)
        XCTAssertFalse(history.canRedo)
        XCTAssertEqual(history.undoActionName, "删除请求")

        history.undo()
        XCTAssertEqual(box.state, s1)
        XCTAssertEqual(history.undoActionName, "新建分组")
        XCTAssertEqual(history.redoActionName, "删除请求")
        XCTAssertTrue(history.canRedo)

        history.undo()
        XCTAssertEqual(box.state, s0)
        XCTAssertFalse(history.canUndo)
        XCTAssertEqual(history.redoActionName, "新建分组")

        history.redo()
        XCTAssertEqual(box.state, s1)
        XCTAssertEqual(history.redoActionName, "删除请求")
        XCTAssertEqual(history.undoActionName, "新建分组")

        history.redo()
        XCTAssertEqual(box.state, s2)
        XCTAssertFalse(history.canRedo)
        XCTAssertTrue(history.canUndo)
        XCTAssertEqual(history.undoActionName, "删除请求")
    }

    func testRedoStackClearedByNewAction() {
        let s0 = snapshot(["A"])
        let s1 = snapshot(["A", "B"])
        let s2 = snapshot(["A", "B", "C"])
        let box = Box(s2)
        let history = makeHistory(box)
        history.record(s0, actionName: "新建分组")
        history.record(s1, actionName: "删除请求")
        history.undo()
        XCTAssertEqual(box.state, s1)
        XCTAssertTrue(history.canRedo)

        // 撤销后做了新操作：重做栈失效
        let s3 = snapshot(["A", "B", "X"])
        history.record(s1, actionName: "移动请求")
        box.state = s3
        XCTAssertFalse(history.canRedo)
        XCTAssertEqual(history.undoActionName, "移动请求")

        history.undo()
        XCTAssertEqual(box.state, s1)
        history.undo()
        XCTAssertEqual(box.state, s0)
    }

    func testUndoWithoutHistoryDoesNothing() {
        let s0 = snapshot(["A"])
        let box = Box(s0)
        let history = makeHistory(box)
        XCTAssertFalse(history.canUndo)
        XCTAssertFalse(history.canRedo)
        history.undo()
        history.redo()
        XCTAssertEqual(box.state, s0)
    }

    func testActionNamesSurviveUndoRedo() {
        let s0 = snapshot(["A"])
        let s1 = snapshot(["A", "B"])
        let box = Box(s1)
        let history = makeHistory(box)
        history.record(s0, actionName: "制作副本")
        XCTAssertEqual(history.undoActionName, "制作副本")

        history.undo()
        XCTAssertEqual(history.undoActionName, "")
        XCTAssertEqual(history.redoActionName, "制作副本")

        history.redo()
        XCTAssertEqual(history.undoActionName, "制作副本")
        XCTAssertEqual(history.redoActionName, "")
    }

    func testRemoveAllActionsClearsBothStacks() {
        let s0 = snapshot(["A"])
        let s1 = snapshot(["A", "B"])
        let box = Box(s1)
        let history = makeHistory(box)
        history.record(s0, actionName: "删除请求")
        history.undo()
        XCTAssertTrue(history.canRedo)
        history.removeAllActions()
        XCTAssertFalse(history.canUndo)
        XCTAssertFalse(history.canRedo)
    }

    func testUndoRestoresNestedCollectionsSnapshot() {
        let a = request("A"), b = request("B")
        let before = WorkspaceSnapshot(collections: [
            CollectionGroup(name: "集合1", items: [.group(CollectionGroup(name: "组", items: [.request(a), .request(b)]))]),
            CollectionGroup(name: "集合2", items: [.request(request("C"))])
        ])
        var after = before
        after.collections[0].removeRequest(id: b.id)
        let box = Box(after)
        let history = makeHistory(box)
        history.record(before, actionName: "删除 2 项")

        XCTAssertNotEqual(box.state, before)
        history.undo()
        XCTAssertEqual(box.state, before)
        XCTAssertEqual(box.state.collections[0].pathOfRequest(id: b.id), ["组"])
        history.redo()
        XCTAssertEqual(box.state, after)
    }
}
