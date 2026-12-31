import XCTest
import AppKit
import TRequestCore
@testable import TRequestApp

/// 侧栏可见操作按钮 + 顶栏布局（发送按钮永远可见、项目路径挪出工具栏）的纯逻辑与 AppModel 接线。
@MainActor
final class SidebarActionTests: XCTestCase {

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        super.tearDown()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-sidebar-action-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeModel(_ root: URL) -> AppModel {
        let model = AppModel()
        model.openOrCreateProject(at: root)
        return model
    }

    // MARK: - 行尾按钮（哪些行显示什么）

    func testAccessoriesPerKind() {
        XCTAssertEqual(SidebarActions.accessories(for: .collection), SidebarRowAccessories(plus: .button, more: true))
        XCTAssertEqual(SidebarActions.accessories(for: .group), SidebarRowAccessories(plus: .menu, more: true))
        XCTAssertEqual(SidebarActions.accessories(for: .request), SidebarRowAccessories(plus: nil, more: true))
        XCTAssertEqual(SidebarActions.accessories(for: .project), .none, "项目区自己有按钮，不再挂行尾按钮")
    }

    func testAccessoryVisibility() {
        // 集合 / 分组标题常显（不用先 hover 才找得到）；请求行 hover 或选中时才显示 ⋯
        XCTAssertTrue(SidebarActions.showsAccessories(kind: .collection, hovered: false, selected: false))
        XCTAssertTrue(SidebarActions.showsAccessories(kind: .group, hovered: false, selected: false))
        XCTAssertFalse(SidebarActions.showsAccessories(kind: .request, hovered: false, selected: false))
        XCTAssertTrue(SidebarActions.showsAccessories(kind: .request, hovered: true, selected: false))
        XCTAssertTrue(SidebarActions.showsAccessories(kind: .request, hovered: false, selected: true))
        XCTAssertFalse(SidebarActions.showsAccessories(kind: .project, hovered: true, selected: true))
    }

    // MARK: - ⋯ 菜单 / 右键菜单动作

    func testCollectionMenuActionsOrder() {
        XCTAssertEqual(
            SidebarActions.moreMenuActions(for: .collection),
            [.newRequest, .newGroup, .rename, .settings, .runCollection, .revealInFinder, .exportOpenAPI, .toggleCollapse, .deleteCollection]
        )
        XCTAssertEqual(SidebarActions.title(for: .revealInFinder, kind: .collection), "在 Finder 中显示集合文件")
        XCTAssertEqual(SidebarActions.title(for: .newGroup, kind: .collection), "新建分组")
    }

    func testGroupMenuActionsAndSubgroupTitle() {
        XCTAssertEqual(SidebarActions.moreMenuActions(for: .group), [.newRequest, .newGroup, .rename, .settings, .deleteGroup])
        XCTAssertEqual(SidebarActions.title(for: .newGroup, kind: .group), "新建子分组")
        XCTAssertEqual(SidebarActions.title(for: .settings, kind: .group), "分组设置…")
        XCTAssertEqual(SidebarActions.title(for: .settings, kind: .collection), "集合设置…")
    }

    func testRequestMenuActionsHasRenameDuplicateDelete() {
        let actions = SidebarActions.moreMenuActions(for: .request)
        XCTAssertEqual(actions, [.newGroup, .moveToGroup, .duplicate, .rename, .copyAsCurl, .copyAsCode, .revealInFinder, .delete])
        XCTAssertEqual(actions.last, .delete, "删除放最后")
        XCTAssertTrue(actions.contains(.rename))
        XCTAssertTrue(actions.contains(.duplicate))
        XCTAssertEqual(SidebarActions.title(for: .moveToGroup, kind: .request), "移动到分组")
    }

    func testProjectMenuActions() {
        XCTAssertEqual(
            SidebarActions.moreMenuActions(for: .project),
            [.newRequest, .newGroup, .newCollection, .revealProject, .copyProjectPath]
        )
        XCTAssertEqual(SidebarActions.title(for: .revealProject, kind: .project), "在 Finder 中显示项目")
        XCTAssertEqual(SidebarActions.title(for: .copyProjectPath, kind: .project), "复制路径")
    }

    func testDividerPositions() {
        XCTAssertEqual(
            SidebarAction.allCases.filter { SidebarActions.showsDivider(before: $0, in: .collection) },
            [.rename, .toggleCollapse, .deleteCollection]
        )
        XCTAssertEqual(
            SidebarAction.allCases.filter { SidebarActions.showsDivider(before: $0, in: .group) },
            [.rename, .deleteGroup]
        )
        XCTAssertEqual(
            SidebarAction.allCases.filter { SidebarActions.showsDivider(before: $0, in: .request) },
            [.delete]
        )
        XCTAssertEqual(
            SidebarAction.allCases.filter { SidebarActions.showsDivider(before: $0, in: .project) },
            [.revealProject]
        )
    }

    func testShortcutHintsAndMenuTitles() {
        XCTAssertEqual(SidebarActions.shortcutHint(for: .newRequest), "⌘N")
        XCTAssertEqual(SidebarActions.shortcutHint(for: .newGroup), "⌥⌘N")
        XCTAssertEqual(SidebarActions.shortcutHint(for: .duplicate), "⌘D")
        XCTAssertEqual(SidebarActions.shortcutHint(for: .delete), "⌘⌫")
        XCTAssertNil(SidebarActions.shortcutHint(for: .rename), "重命名是选中后按 Return，不写进菜单标题")
        XCTAssertNil(SidebarActions.shortcutHint(for: .newCollection))

        XCTAssertEqual(SidebarActions.menuTitle(for: .newRequest, kind: .collection), "新建请求  ⌘N")
        XCTAssertEqual(SidebarActions.menuTitle(for: .newGroup, kind: .group), "新建子分组  ⌥⌘N")
        XCTAssertEqual(SidebarActions.menuTitle(for: .copyAsCurl, kind: .request), "复制为 cURL")
    }

    func testEnglishTitlesContainNoCJK() {
        L10n.setLanguageOverride(.english)
        let cjk = CharacterSet(charactersIn: Unicode.Scalar(0x4E00)!...Unicode.Scalar(0x9FFF)!)
        for kind in [SidebarItemKind.project, .collection, .group, .request] {
            for action in SidebarAction.allCases {
                let title = SidebarActions.title(for: action, kind: kind)
                XCTAssertFalse(title.isEmpty, "\(kind)/\(action) 英文标题不能为空")
                XCTAssertNil(title.rangeOfCharacter(from: cjk), "\(kind)/\(action) 英文标题里不能有中文：\(title)")
                XCTAssertNil(SidebarActions.menuTitle(for: action, kind: kind).rangeOfCharacter(from: cjk))
            }
        }
        XCTAssertEqual(SidebarActions.title(for: .newGroup, kind: .group), "New Subgroup")
        XCTAssertEqual(SidebarActions.title(for: .settings, kind: .collection), "Collection Settings…")
        XCTAssertEqual(SidebarActions.menuTitle(for: .newRequest, kind: .project), "New Request  ⌘N")
    }

    // MARK: - 工具栏宽度预算（发送按钮永远可见）

    func testToolbarBudgetKeepsSendButtonAtAnyWidth() {
        for available in [CGFloat(0), 120, 200, 300, 400, 700, 1200] {
            let budget = RequestToolbarLayout.budget(availableWidth: available)
            XCTAssertEqual(budget.sendWidth, RequestToolbarLayout.sendWidth, "可用宽度 \(available) 时发送按钮宽度不变")
            XCTAssertEqual(budget.methodWidth, RequestToolbarLayout.methodWidth)
            XCTAssertGreaterThanOrEqual(budget.urlWidth, RequestToolbarLayout.urlMinWidth)
            XCTAssertLessThanOrEqual(budget.urlWidth, RequestToolbarLayout.urlMaxWidth)
        }
    }

    func testToolbarBudgetAllocatesSpareWidthToURL() {
        // 400 - 88(方法) - 84(发送) - 16(间距) = 212
        let tight = RequestToolbarLayout.budget(availableWidth: 400)
        XCTAssertEqual(tight.urlWidth, 212, accuracy: 0.001)
        // 很宽时 URL 封顶，多余宽度不撑大（留给工具栏空白 / 居中）
        let wide = RequestToolbarLayout.budget(availableWidth: 2000)
        XCTAssertEqual(wide.urlWidth, RequestToolbarLayout.urlMaxWidth)
        XCTAssertEqual(wide.totalWidth, RequestToolbarLayout.methodWidth + RequestToolbarLayout.urlMaxWidth + RequestToolbarLayout.sendWidth + RequestToolbarLayout.spacing * 2, accuracy: 0.001)
    }

    func testMinimumWindowWidthFitsToolbar() {
        XCTAssertTrue(RequestToolbarLayout.fitsAtMinimumWindowWidth(), "最窄窗口（\(MainWindowLayout.minWidth)）必须放得下方法 + 最小 URL + 发送按钮")
        XCTAssertLessThanOrEqual(RequestToolbarLayout.minimumWindowWidth, MainWindowLayout.minWidth)
        let available = RequestToolbarLayout.availableWidth(windowWidth: MainWindowLayout.minWidth)
        let needed = RequestToolbarLayout.methodWidth + RequestToolbarLayout.urlMinWidth + RequestToolbarLayout.sendWidth + RequestToolbarLayout.spacing * 2
        XCTAssertGreaterThanOrEqual(available, needed, "最窄窗口下主工具栏可用宽度 ≥ 三件套最小宽")
        XCTAssertGreaterThanOrEqual(RequestToolbarLayout.budget(availableWidth: available).urlWidth, RequestToolbarLayout.urlMinWidth)
    }

    func testAdaptiveURLWidthKeepsEntireToolbarAtMinimumWindowWidth() {
        // 最窄窗口（900）：URL 缩到最小，整条工具栏（方法 + URL + 发送 + 环境）仍留在工具栏里（预算内）。
        XCTAssertEqual(RequestToolbarLayout.adaptiveURLWidth(windowWidth: MainWindowLayout.minWidth), RequestToolbarLayout.urlMinWidth)
        // 实测（统一工具栏）：发送按钮内容宽 ~65pt（`sendWidth` 84 是按「取消 / Cancel」留的预算余量），
        // 侧栏开关+标题最小 325 + 环境 150 + 右留白 35 + 方法 88 + URL 96 + 发送 65 + 两段间距 16 = 896 ≤ 900。
        let measuredSendContentWidth: CGFloat = 65
        let group = RequestToolbarLayout.methodWidth + RequestToolbarLayout.urlMinWidth + measuredSendContentWidth + RequestToolbarLayout.spacing * 2
        XCTAssertLessThanOrEqual(
            RequestToolbarLayout.fixedToolbarChrome + group, MainWindowLayout.minWidth,
            "最窄窗口（\(MainWindowLayout.minWidth)）下整条工具栏（含环境选择）不超出窗口宽度"
        )
        // 宽度未知（首次布局前）先按最小宽排，避免窄窗首次布局就被收进溢出菜单
        XCTAssertEqual(RequestToolbarLayout.adaptiveURLWidth(windowWidth: 0), RequestToolbarLayout.urlMinWidth)
        // 宽窗恢复默认 ideal 宽，不再增长
        for width: CGFloat in [1280, 1440, 1920] {
            XCTAssertEqual(RequestToolbarLayout.adaptiveURLWidth(windowWidth: width), RequestToolbarLayout.urlIdealWidth, "窗口 \(width) 时 URL 恢复默认宽")
        }
        // 单调不减，且始终夹在 [urlMinWidth, urlIdealWidth]
        var last: CGFloat = 0
        for width in stride(from: CGFloat(600), through: 1400, by: 50) {
            let url = RequestToolbarLayout.adaptiveURLWidth(windowWidth: width)
            XCTAssertGreaterThanOrEqual(url, RequestToolbarLayout.urlMinWidth)
            XCTAssertLessThanOrEqual(url, RequestToolbarLayout.urlIdealWidth)
            XCTAssertGreaterThanOrEqual(url, last, "窗口越宽 URL 不能变窄（\(width)）")
            last = url
        }
    }

    func testWindowLayoutConstants() {
        XCTAssertEqual(MainWindowLayout.minWidth, 900)
        XCTAssertEqual(MainWindowLayout.minHeight, 560)
        XCTAssertLessThan(MainWindowLayout.sidebarMinWidth, MainWindowLayout.sidebarIdealWidth)
        XCTAssertLessThan(MainWindowLayout.sidebarIdealWidth, MainWindowLayout.sidebarMaxWidth)
        XCTAssertGreaterThan(MainWindowLayout.defaultWidth, MainWindowLayout.minWidth)
        XCTAssertGreaterThan(MainWindowLayout.defaultHeight, MainWindowLayout.minHeight)
        XCTAssertEqual(RequestToolbarLayout.environmentPickerWidth, 150)
    }

    // MARK: - 项目路径展示

    func testAbbreviatedPathReplacesHomePrefix() {
        XCTAssertEqual(
            ProjectPathPresentation.abbreviated("/Users/me/Projects/demo", homeDirectory: "/Users/me"),
            "~/Projects/demo"
        )
        XCTAssertEqual(ProjectPathPresentation.abbreviated("/Users/me", homeDirectory: "/Users/me"), "~")
        XCTAssertEqual(ProjectPathPresentation.abbreviated("/Users/me/", homeDirectory: "/Users/me/"), "~/")
        XCTAssertEqual(
            ProjectPathPresentation.abbreviated("/Users/me2/demo", homeDirectory: "/Users/me"),
            "/Users/me2/demo",
            "只有真正在主目录下才缩成 ~（不能把 /Users/me2 误当成 /Users/me 的子路径）"
        )
        XCTAssertEqual(ProjectPathPresentation.abbreviated("/tmp/demo", homeDirectory: "/Users/me"), "/tmp/demo")
        XCTAssertEqual(ProjectPathPresentation.abbreviated("", homeDirectory: "/Users/me"), "")
    }

    func testWindowTitleAndPathHelpers() {
        XCTAssertEqual(ProjectPathPresentation.windowTitle(projectName: "tRequestProject", hasProject: true), "tRequestProject")
        XCTAssertEqual(ProjectPathPresentation.windowTitle(projectName: "未打开项目", hasProject: false), "tRequest")
        XCTAssertEqual(ProjectPathPresentation.fullPath(for: nil), "")
        let url = URL(fileURLWithPath: "/tmp/demo")
        XCTAssertEqual(ProjectPathPresentation.fullPath(for: url), "/tmp/demo")
        XCTAssertNil(ProjectPathPresentation.representedURL(for: nil))
        XCTAssertEqual(ProjectPathPresentation.representedURL(for: URL(fileURLWithPath: "/tmp/demo/../demo")), url.standardizedFileURL)
    }

    // MARK: - AppModel：新建请求 / 分组 / 集合

    func testNewRequestInCollectionAppendsToThatCollectionAndSelects() throws {
        let model = makeModel(makeTemporaryDirectory())
        model.newRequest()
        let firstCollectionID = try XCTUnwrap(model.sidebarSections.first?.id)
        let secondID = try XCTUnwrap(model.newCollection())
        model.collapsedCollectionIDs.insert(secondID)

        let requestID = try XCTUnwrap(model.newRequest(inCollection: secondID))
        XCTAssertEqual(model.primaryRequestID, requestID, "新请求自动选中")
        XCTAssertEqual(model.selectedRequestIDs, [requestID])
        XCTAssertFalse(model.collapsedCollectionIDs.contains(secondID), "新请求所在集合自动展开")
        XCTAssertNotNil(model.collections.first(where: { $0.id == secondID })?.request(withID: requestID))
        XCTAssertNil(model.collections.first(where: { $0.id == firstCollectionID })?.request(withID: requestID), "不会落到别的集合")
        XCTAssertEqual(model.message, "已新建请求「新请求」")
    }

    func testNewRequestInGroupAppendsToGroupAndExpands() throws {
        let model = makeModel(makeTemporaryDirectory())
        model.newRequest()
        let collectionID = try XCTUnwrap(model.sidebarSections.first?.id)
        let groupID = try XCTUnwrap(model.newGroup(inCollection: collectionID))
        model.collapsedCollectionIDs.insert(collectionID)
        model.collapsedCollectionIDs.insert(groupID)

        let requestID = try XCTUnwrap(model.newRequest(inCollection: collectionID, groupID: groupID))
        XCTAssertNotNil(model.collections.first(where: { $0.id == collectionID })?.group(withID: groupID)?.request(withID: requestID), "请求落在分组里")
        XCTAssertFalse(model.collapsedCollectionIDs.contains(collectionID))
        XCTAssertFalse(model.collapsedCollectionIDs.contains(groupID), "分组也展开，才能看到新请求")
        XCTAssertEqual(model.primaryRequestID, requestID)
    }

    func testNewGroupCreatesEmptyGroupWithUniqueNameAndBeginsRename() throws {
        let model = makeModel(makeTemporaryDirectory())
        let collectionID = try XCTUnwrap(model.newCollection())

        let firstGroupID = try XCTUnwrap(model.newGroup(inCollection: collectionID))
        let first = try XCTUnwrap(model.collections.first(where: { $0.id == collectionID })?.group(withID: firstGroupID))
        XCTAssertEqual(first.name, "新建分组")
        XCTAssertTrue(first.items.isEmpty, "空分组也能单独建")
        XCTAssertEqual(model.editingSidebarID, firstGroupID, "建完立刻进入行内改名")

        let secondGroupID = try XCTUnwrap(model.newGroup(inCollection: collectionID))
        let second = try XCTUnwrap(model.collections.first(where: { $0.id == collectionID })?.group(withID: secondGroupID))
        XCTAssertEqual(second.name, "新建分组 2", "重名自动编号")

        // 可撤销
        let before = model.collections.count
        model.undo()
        XCTAssertEqual(model.collections.count, before)
        XCTAssertNil(model.collections.first(where: { $0.id == collectionID })?.group(withID: secondGroupID), "撤销后第二个分组消失")
        XCTAssertNotNil(model.collections.first(where: { $0.id == collectionID })?.group(withID: firstGroupID))
    }

    func testNewGroupNestedSubgroup() throws {
        let model = makeModel(makeTemporaryDirectory())
        let collectionID = try XCTUnwrap(model.newCollection())
        let parentID = try XCTUnwrap(model.newGroup(inCollection: collectionID))

        let nestedID = try XCTUnwrap(model.newGroup(inCollection: collectionID, parentGroupID: parentID))
        let parent = try XCTUnwrap(model.collections.first(where: { $0.id == collectionID })?.group(withID: parentID))
        XCTAssertNotNil(parent.group(withID: nestedID), "子分组挂在父分组下")
        XCTAssertEqual(parent.group(withID: nestedID)?.name, "新建分组 2")
    }

    func testNewCollectionUniqueNameAndUndoRemovesIt() throws {
        let model = makeModel(makeTemporaryDirectory())
        let baseCount = model.collections.count

        let firstID = try XCTUnwrap(model.newCollection())
        let secondID = try XCTUnwrap(model.newCollection())
        XCTAssertEqual(model.collections.count, baseCount + 2)
        XCTAssertEqual(model.collections.first(where: { $0.id == firstID })?.name, "新集合")
        XCTAssertEqual(model.collections.first(where: { $0.id == secondID })?.name, "新集合 2")
        XCTAssertEqual(model.message, "已新建集合「新集合 2」")
        XCTAssertEqual(model.sidebarSections.count, baseCount + 2)

        model.undo()
        XCTAssertEqual(model.collections.count, baseCount + 1)
        XCTAssertNil(model.collections.first(where: { $0.id == secondID }), "撤销新建集合后它消失")
        XCTAssertNotNil(model.collections.first(where: { $0.id == firstID }))
    }

    func testNewGroupFromSelectionWrapsSelectedRequests() throws {
        let model = makeModel(makeTemporaryDirectory())
        model.newRequest()
        let firstID = try XCTUnwrap(model.primaryRequestID)
        model.newRequest()
        let secondID = try XCTUnwrap(model.primaryRequestID)
        model.selectedRequestIDs = [firstID, secondID]

        let groupID = try XCTUnwrap(model.newGroupFromSelectionOrFirstCollection())
        let collection = try XCTUnwrap(model.collections.first(where: { $0.id == model.collectionID(containing: firstID) }))
        let group = try XCTUnwrap(collection.group(withID: groupID))
        XCTAssertEqual(group.name, "新建分组")
        XCTAssertNotNil(group.request(withID: firstID), "所选请求被包进新分组")
        XCTAssertNotNil(group.request(withID: secondID))
        XCTAssertEqual(model.editingSidebarID, groupID)
    }

    func testNewGroupFromSelectionCreatesEmptyGroupWhenNothingSelected() throws {
        let model = makeModel(makeTemporaryDirectory())
        model.newRequest()
        let collectionID = try XCTUnwrap(model.sidebarSections.first?.id)
        model.selectedRequestIDs = []
        let groupID = try XCTUnwrap(model.newGroupFromSelectionOrFirstCollection())
        let group = try XCTUnwrap(model.collections.first(where: { $0.id == collectionID })?.group(withID: groupID))
        XCTAssertTrue(group.items.isEmpty)
    }

    func testNewActionsFailWithoutProject() {
        let model = AppModel()
        XCTAssertNil(model.newCollection())
        XCTAssertEqual(model.message, "请先新建或打开一个项目")
        XCTAssertNil(model.newGroup(inCollection: UUID()))
        XCTAssertNil(model.newRequest(inCollection: UUID()))
        XCTAssertFalse(model.performSidebarAction(.newRequest, target: .project))
        XCTAssertFalse(model.copyProjectPath())
    }

    // MARK: - AppModel：侧栏动作分发

    func testPerformNewRequestByTarget() throws {
        let model = makeModel(makeTemporaryDirectory())
        let collectionID = try XCTUnwrap(model.newCollection())

        // .project → 第一个集合
        XCTAssertTrue(model.performSidebarAction(.newRequest, target: .project))
        let projectRequestID = try XCTUnwrap(model.primaryRequestID)
        XCTAssertNotNil(model.collections.first(where: { $0.id == collectionID })?.request(withID: projectRequestID))

        // .collection(x) → 该集合
        let secondCollectionID = try XCTUnwrap(model.newCollection())
        XCTAssertTrue(model.performSidebarAction(.newRequest, target: .collection(secondCollectionID)))
        let collectionRequestID = try XCTUnwrap(model.primaryRequestID)
        XCTAssertNotNil(model.collections.first(where: { $0.id == secondCollectionID })?.request(withID: collectionRequestID))

        // .group(g, collectionID) → 该分组
        let groupID = try XCTUnwrap(model.newGroup(inCollection: secondCollectionID))
        XCTAssertTrue(model.performSidebarAction(.newRequest, target: .group(groupID, collectionID: secondCollectionID)))
        let groupRequestID = try XCTUnwrap(model.primaryRequestID)
        XCTAssertNotNil(model.collections.first(where: { $0.id == secondCollectionID })?.group(withID: groupID)?.request(withID: groupRequestID))

        // .request(r) → r 所在集合顶层
        XCTAssertTrue(model.performSidebarAction(.newRequest, target: .request(projectRequestID)))
        let siblingID = try XCTUnwrap(model.primaryRequestID)
        XCTAssertNotNil(model.collections.first(where: { $0.id == collectionID })?.request(withID: siblingID))
    }

    func testPerformNewGroupByTarget() throws {
        let model = makeModel(makeTemporaryDirectory())
        let collectionID = try XCTUnwrap(model.newCollection())

        XCTAssertTrue(model.performSidebarAction(.newGroup, target: .collection(collectionID)))
        let topGroupID = try XCTUnwrap(model.editingSidebarID)
        XCTAssertNotNil(model.collections.first(where: { $0.id == collectionID })?.group(withID: topGroupID))
        XCTAssertEqual(model.currentGroupName(for: topGroupID), "新建分组")

        XCTAssertTrue(model.performSidebarAction(.newGroup, target: .group(topGroupID, collectionID: collectionID)))
        let nestedID = try XCTUnwrap(model.editingSidebarID)
        XCTAssertNotNil(model.collections.first(where: { $0.id == collectionID })?.group(withID: topGroupID)?.group(withID: nestedID))

        XCTAssertFalse(model.performSidebarAction(.newGroup, target: .project), "项目级没有「用所选建分组」，交给文件菜单的 newGroupFromSelectionOrFirstCollection")
        XCTAssertFalse(model.performSidebarAction(.newGroup, target: .request(UUID())))
    }

    func testPerformNewCollection() throws {
        let model = makeModel(makeTemporaryDirectory())
        let baseCount = model.collections.count
        XCTAssertTrue(model.performSidebarAction(.newCollection, target: .project))
        XCTAssertEqual(model.collections.count, baseCount + 1)
    }

    func testPerformRenameSelectsRequestAndBeginsInlineEditing() throws {
        let model = makeModel(makeTemporaryDirectory())
        model.newRequest()
        let firstID = try XCTUnwrap(model.primaryRequestID)
        model.newRequest()
        let secondID = try XCTUnwrap(model.primaryRequestID)
        let collectionID = try XCTUnwrap(model.sidebarSections.first?.id)

        // 未选中的请求行点「重命名」→ 先选中再进入行内改名
        XCTAssertTrue(model.performSidebarAction(.rename, target: .request(firstID)))
        XCTAssertEqual(model.selectedRequestIDs, [firstID])
        XCTAssertEqual(model.editingSidebarID, firstID)

        // 集合标题重命名
        XCTAssertTrue(model.performSidebarAction(.rename, target: .collection(collectionID)))
        XCTAssertEqual(model.editingSidebarID, collectionID)

        // 分组
        let groupID = try XCTUnwrap(model.newGroup(inCollection: collectionID))
        model.editingSidebarID = nil
        XCTAssertTrue(model.performSidebarAction(.rename, target: .group(groupID, collectionID: collectionID)))
        XCTAssertEqual(model.editingSidebarID, groupID)

        // 不存在的条目
        XCTAssertFalse(model.performSidebarAction(.rename, target: .request(UUID())))
        XCTAssertFalse(model.performSidebarAction(.rename, target: .project))

        // 文件菜单「重命名」：选中主项
        model.selectOnly(secondID)
        XCTAssertTrue(model.renameSelectedItem())
        XCTAssertEqual(model.editingSidebarID, secondID)
        XCTAssertFalse(model.beginRenameItem(id: UUID()))
    }

    func testPerformDuplicateAndDeleteUseSelectionWhenRowSelected() throws {
        let model = makeModel(makeTemporaryDirectory())
        model.newRequest()
        let firstID = try XCTUnwrap(model.primaryRequestID)
        model.newRequest()
        let secondID = try XCTUnwrap(model.primaryRequestID)
        model.selectedRequestIDs = [firstID, secondID]

        XCTAssertTrue(model.performSidebarAction(.duplicate, target: .request(firstID)))
        XCTAssertEqual(model.selectedRequestIDs.count, 2, "多选时复制整组")
        let allIDs = Set(model.sidebarSections.flatMap { $0.requests.map(\.id) })
        XCTAssertEqual(allIDs.count, 4)

        let firstCopy = try XCTUnwrap(model.primaryRequestID)
        XCTAssertTrue(allIDs.contains(firstCopy))
        // 选中的行点「删除」→ 删整个选区；没选中的行只删它自己
        model.selectedRequestIDs = [firstID, secondID]
        XCTAssertTrue(model.performSidebarAction(.delete, target: .request(firstID)))
        let remainIDs = Set(model.sidebarSections.flatMap { $0.requests.map(\.id) })
        XCTAssertFalse(remainIDs.contains(firstID))
        XCTAssertFalse(remainIDs.contains(secondID))
        XCTAssertEqual(remainIDs.count, 2)

        let keep = remainIDs.min()!
        let other = remainIDs.first(where: { $0 != keep })!
        model.selectedRequestIDs = [keep]
        XCTAssertTrue(model.performSidebarAction(.delete, target: .request(other)))
        let after = Set(model.sidebarSections.flatMap { $0.requests.map(\.id) })
        XCTAssertEqual(after, [keep], "点未选中的行只删那一行，不动原选区")
        XCTAssertEqual(model.selectedRequestIDs, [keep], "原选区保留")
    }

    func testPerformToggleCollapseAndCopyAsCurlGuards() throws {
        let model = makeModel(makeTemporaryDirectory())
        model.newRequest()
        let requestID = try XCTUnwrap(model.primaryRequestID)
        let collectionID = try XCTUnwrap(model.sidebarSections.first?.id)

        XCTAssertTrue(model.performSidebarAction(.toggleCollapse, target: .collection(collectionID)))
        XCTAssertTrue(model.collapsedCollectionIDs.contains(collectionID))
        XCTAssertTrue(model.performSidebarAction(.toggleCollapse, target: .collection(collectionID)))
        XCTAssertFalse(model.collapsedCollectionIDs.contains(collectionID))
        XCTAssertFalse(model.performSidebarAction(.toggleCollapse, target: .project))
        XCTAssertFalse(model.performSidebarAction(.toggleCollapse, target: .request(requestID)))

        // 子菜单动作不由分发处理
        XCTAssertFalse(model.performSidebarAction(.copyAsCode, target: .request(requestID)))
        XCTAssertFalse(model.performSidebarAction(.moveToGroup, target: .request(requestID)))
        XCTAssertFalse(model.performSidebarAction(.duplicate, target: .collection(collectionID)))
        XCTAssertFalse(model.performSidebarAction(.delete, target: .project))

        // 复制为 cURL 走模型方法
        let model2 = makeModel(makeTemporaryDirectory())
        model2.newRequest()
        let id2 = try XCTUnwrap(model2.primaryRequestID)
        XCTAssertTrue(model2.performSidebarAction(.copyAsCurl, target: .request(id2)))
    }

    func testCopyProjectPathWritesPasteboard() throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        XCTAssertTrue(model.performSidebarAction(.copyProjectPath, target: .project))
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), root.path)
        XCTAssertEqual(model.message, "已复制项目路径")
    }
}
