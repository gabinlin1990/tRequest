import XCTest
import AppKit
import TRequestCore
@testable import TRequestApp

/// 侧栏点选修复相关的纯逻辑：行框命中、AppModel 的侧栏条目类型 / 折叠切换。
@MainActor
final class SidebarPointerTests: XCTestCase {

    // MARK: - 行框命中

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testHitTestReturnsContainingFrame() {
        let a = UUID()
        let b = UUID()
        let frames: [UUID: CGRect] = [
            a: CGRect(x: 0, y: 0, width: 200, height: 28),
            b: CGRect(x: 0, y: 28, width: 200, height: 28)
        ]
        XCTAssertEqual(SidebarPointerResolver.hitTest(point: CGPoint(x: 50, y: 10), frames: frames), a)
        XCTAssertEqual(SidebarPointerResolver.hitTest(point: CGPoint(x: 199, y: 30), frames: frames), b)
        XCTAssertNil(SidebarPointerResolver.hitTest(point: CGPoint(x: 50, y: 60), frames: frames), "行框外不命中")
        XCTAssertNil(SidebarPointerResolver.hitTest(point: CGPoint(x: -1, y: 10), frames: frames), "左侧列表外不命中")
    }

    func testHitTestIgnoresEmptyFrames() {
        XCTAssertNil(SidebarPointerResolver.hitTest(point: CGPoint(x: 10, y: 10), frames: [:]))
        let id = UUID()
        let empty: [UUID: CGRect] = [id: .zero]
        XCTAssertNil(SidebarPointerResolver.hitTest(point: CGPoint(x: 10, y: 10), frames: empty))
    }

    func testActionSingleClickOnRequestLeavesSelectionToNativeList() {
        let requestID = UUID()
        let frames: [UUID: CGRect] = [requestID: CGRect(x: 0, y: 10, width: 200, height: 28)]
        let action = SidebarPointerResolver.action(
            point: CGPoint(x: 50, y: 20),
            clickCount: 1,
            modifiers: [],
            frames: frames,
            isRequest: { $0 == requestID },
            isSearching: false
        )
        XCTAssertEqual(action, .none, "请求行单击不能被旁路监听消费，交给 List 原生单选/多选")
    }

    func testActionDoubleClickOnRequestRenames() {
        let requestID = UUID()
        let frames: [UUID: CGRect] = [requestID: CGRect(x: 0, y: 10, width: 200, height: 28)]
        let action = SidebarPointerResolver.action(
            point: CGPoint(x: 50, y: 20),
            clickCount: 2,
            modifiers: [],
            frames: frames,
            isRequest: { $0 == requestID },
            isSearching: false
        )
        XCTAssertEqual(action, .rename(requestID))
    }

    func testActionOnHeaderClickTogglesAndDoubleClickRenames() {
        let headerID = UUID()
        let frames: [UUID: CGRect] = [headerID: CGRect(x: 0, y: 0, width: 200, height: 28)]
        func resolve(_ clickCount: Int, _ modifiers: NSEvent.ModifierFlags = [], searching: Bool = false) -> SidebarPointerAction {
            SidebarPointerResolver.action(
                point: CGPoint(x: 50, y: 10),
                clickCount: clickCount,
                modifiers: modifiers,
                frames: frames,
                isRequest: { _ in false },
                isSearching: searching
            )
        }
        XCTAssertEqual(resolve(1), .toggleCollapse(headerID), "标题单击折叠切换")
        XCTAssertEqual(resolve(2), .rename(headerID), "标题双击改名")
        XCTAssertEqual(resolve(1, [.command]), .none, "⌘-click 标题不切换折叠")
        XCTAssertEqual(resolve(1, [.shift]), .none, "Shift-click 标题不切换折叠")
        XCTAssertEqual(resolve(1, searching: true), .none, "搜索时强制展开，不切换折叠")
    }

    func testActionOutsideFramesIsNone() {
        let requestID = UUID()
        let frames: [UUID: CGRect] = [requestID: CGRect(x: 0, y: 10, width: 200, height: 28)]
        let action = SidebarPointerResolver.action(
            point: CGPoint(x: 50, y: 80),
            clickCount: 2,
            modifiers: [],
            frames: frames,
            isRequest: { _ in true },
            isSearching: false
        )
        XCTAssertEqual(action, .none)
    }

    // MARK: - AppModel 侧栏条目

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-sidebar-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testSidebarItemIsRequestDistinguishesRequestsFromCollectionAndGroup() throws {
        let model = AppModel()
        model.openOrCreateProject(at: makeTemporaryDirectory())
        model.newRequest()
        let requestID = try XCTUnwrap(model.primaryRequestID)
        let collectionID = try XCTUnwrap(model.sidebarSections.first?.id)

        XCTAssertTrue(model.sidebarItemIsRequest(id: requestID))
        XCTAssertFalse(model.sidebarItemIsRequest(id: collectionID), "集合标题不是请求")
        XCTAssertFalse(model.sidebarItemIsRequest(id: UUID()), "未知 id 不是请求")

        let groupID = try XCTUnwrap(model.groupRequests(ids: [requestID]))
        XCTAssertFalse(model.sidebarItemIsRequest(id: groupID), "分组标题不是请求")
        XCTAssertEqual(model.sidebarItemName(for: groupID), CollectionGroup.defaultGroupName)
    }

    func testToggleSidebarCollapsedTogglesSet() throws {
        let model = AppModel()
        model.openOrCreateProject(at: makeTemporaryDirectory())
        model.newRequest()
        let collectionID = try XCTUnwrap(model.sidebarSections.first?.id)

        XCTAssertFalse(model.collapsedCollectionIDs.contains(collectionID))
        model.toggleSidebarCollapsed(id: collectionID)
        XCTAssertTrue(model.collapsedCollectionIDs.contains(collectionID))
        model.toggleSidebarCollapsed(id: collectionID)
        XCTAssertFalse(model.collapsedCollectionIDs.contains(collectionID))
    }

    func testMultiSelectionStaysSyncedWithPrimary() throws {
        let model = AppModel()
        model.openOrCreateProject(at: makeTemporaryDirectory())
        model.newRequest()
        let firstID = try XCTUnwrap(model.primaryRequestID)
        model.newRequest()
        let secondID = try XCTUnwrap(model.primaryRequestID)
        XCTAssertNotEqual(firstID, secondID)

        // 模拟 List(selection:) 回写多选集合：两个 id 都在，主项按选区变化推断
        model.selectedRequestIDs = [firstID, secondID]
        XCTAssertEqual(model.selectedRequestIDs, [firstID, secondID])
        XCTAssertTrue(model.selectedRequestIDs.contains(try XCTUnwrap(model.primaryRequestID)))
        XCTAssertEqual(model.selectedRequests.count, 2)
    }
}
