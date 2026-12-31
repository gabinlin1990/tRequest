import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// 分组树状管理 + 单父树不变量（App 侧）：
/// - 侧栏扁平行（`SidebarListRowBuilder`）：层级深度 / 缩进 / 折叠 / 搜索展开 / 计数 / 顺序；
/// - 「移动到分组」嵌套菜单数据（`GroupMoveMenu`）：树状、不含请求、顺序与树一致；
/// - AppModel 各操作后 `treeIntegrityIssues()` 必须为空、同一请求只出现一次（移动 / 分组 / 复制 / 撤销重做 / 导入 / 加载）；
/// - 分组设置面包屑（集合 / 分组 / 子分组）。
@MainActor
final class SidebarTreeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        super.tearDown()
    }

    // MARK: - 辅助

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-sidebar-tree-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func seedProject(_ root: URL, collections: [CollectionGroup]) throws {
        let store = try ProjectStore.createProject(at: root, name: "P", initGit: false)
        for collection in collections {
            try store.save(collection: collection)
        }
    }

    private func openProject(_ root: URL, collections: [CollectionGroup]) throws -> AppModel {
        try seedProject(root, collections: collections)
        let model = AppModel()
        model.openOrCreateProject(at: root)
        return model
    }

    private func request(_ name: String, id: UUID = UUID()) -> APIRequest {
        APIRequest(id: id, name: name, method: .get, url: "https://example.test/\(name)")
    }

    private func group(_ name: String, id: UUID = UUID(), _ items: [CollectionItem]) -> CollectionGroup {
        CollectionGroup(id: id, name: name, items: items)
    }

    /// 侧栏里某条请求出现的次数（按扁平行统计 = 用户看到的行数）。
    private func occurrences(of requestID: UUID, in model: AppModel, collapsed: Set<UUID> = []) -> Int {
        let rows = SidebarListRowBuilder.rows(
            sections: model.sidebarSections,
            collapsed: collapsed,
            isSearching: false
        )
        return rows.filter { row in
            if case .request(let request, _) = row.kind { return request.id == requestID }
            return false
        }.count
    }

    // MARK: - SidebarListRowBuilder：树状呈现

    private func sampleSections() -> [SidebarSection] {
        // 集合：顶层 A、分组 G1（B、子分组 G2（C）、D）、顶层 E
        let a = SidebarRequest(id: UUID(), name: "A", method: .get, path: [])
        let b = SidebarRequest(id: UUID(), name: "B", method: .get, path: ["G1"])
        let c = SidebarRequest(id: UUID(), name: "C", method: .get, path: ["G1", "G2"])
        let d = SidebarRequest(id: UUID(), name: "D", method: .get, path: ["G1"])
        let e = SidebarRequest(id: UUID(), name: "E", method: .post, path: [])
        let g2 = SidebarGroup(id: UUID(), name: "G2", children: [.request(c)])
        let g1 = SidebarGroup(id: UUID(), name: "G1", children: [.request(b), .group(g2), .request(d)])
        return [
            SidebarSection(
                id: UUID(),
                title: "主集合",
                requests: [a, b, c, d, e],
                nodes: [.request(a), .group(g1), .request(e)]
            )
        ]
    }

    func testRowsFlattenTreeWithDepthIndentAndOrder() {
        let sections = sampleSections()
        let rows = SidebarListRowBuilder.rows(sections: sections, collapsed: [], isSearching: false)
        XCTAssertEqual(rows.map(\.depth), [0, 1, 1, 2, 2, 3, 2, 1], "集合 0 → 顶层 1 → G1 1 → G1 子项 2 → G2 2 → G2 子项 3 → …")
        let names: [String] = rows.map { row in
            switch row.kind {
            case .collection(_, let title, _): return title
            case .group(_, let name, _, _, _, _): return name
            case .request(let request, _): return request.name
            }
        }
        XCTAssertEqual(names, ["主集合", "A", "G1", "B", "G2", "C", "D", "E"], "深度优先、和树里的先后顺序一致")

        // 缩进：depth 0 / 1 不缩进，depth 2 = 14pt，depth 3 = 28pt
        XCTAssertEqual(SidebarListRowBuilder.indent(forDepth: 0), 0)
        XCTAssertEqual(SidebarListRowBuilder.indent(forDepth: 1), 0)
        XCTAssertEqual(SidebarListRowBuilder.indent(forDepth: 2), 14)
        XCTAssertEqual(SidebarListRowBuilder.indent(forDepth: 3), 28)
    }

    func testRowsCarryCountsForCollectionAndGroups() {
        let rows = SidebarListRowBuilder.rows(sections: sampleSections(), collapsed: [], isSearching: false)
        guard case .collection(_, _, let total) = rows[0].kind else { return XCTFail("第一行是集合标题") }
        XCTAssertEqual(total, 5, "集合里共 5 条请求")

        guard case .group(_, let name, _, let requestCount, let subgroupCount, let expanded) = rows[2].kind else {
            return XCTFail("第三行是 G1")
        }
        XCTAssertEqual(name, "G1")
        XCTAssertEqual(requestCount, 3, "G1 子树里 B / C / D 共 3 条（含子分组）")
        XCTAssertEqual(subgroupCount, 1, "直属子分组 1 个（G2）")
        XCTAssertTrue(expanded)

        guard case .group(_, _, _, let g2Count, let g2Subgroups, _) = rows[4].kind else {
            return XCTFail("第五行是 G2")
        }
        XCTAssertEqual(g2Count, 1)
        XCTAssertEqual(g2Subgroups, 0)
    }

    func testCollapsedCollectionHidesAllChildRows() {
        let sections = sampleSections()
        let collectionID = sections[0].id
        let rows = SidebarListRowBuilder.rows(sections: sections, collapsed: [collectionID], isSearching: false)
        XCTAssertEqual(rows.count, 1, "折叠集合只剩集合标题行")
        XCTAssertEqual(rows[0].depth, 0)
    }

    func testCollapsedGroupKeepsOwnRowAndCountsButHidesDescendants() {
        let sections = sampleSections()
        guard case .group(let g1ID, _, _, _, _, _) = SidebarListRowBuilder.rows(sections: sections, collapsed: [], isSearching: false)[2].kind
        else { return XCTFail("G1 行") }

        let rows = SidebarListRowBuilder.rows(sections: sections, collapsed: [g1ID], isSearching: false)
        let names: [String] = rows.map { row in
            switch row.kind {
            case .collection(_, let title, _): return title
            case .group(_, let name, _, _, _, _): return name
            case .request(let request, _): return request.name
            }
        }
        XCTAssertEqual(names, ["主集合", "A", "G1", "E"], "G1 折叠：B / G2 / C / D 都不显示")
        guard case .group(_, _, _, let count, _, let expanded) = rows[2].kind else { return XCTFail("G1 行") }
        XCTAssertEqual(count, 3, "折叠时计数仍在")
        XCTAssertFalse(expanded)
    }

    func testSearchingExpandsEverythingEvenWhenCollapsed() {
        let sections = sampleSections()
        let collectionID = sections[0].id
        let g1ID: UUID = {
            if case .group(let id, _, _, _, _, _) = SidebarListRowBuilder.rows(sections: sections, collapsed: [], isSearching: false)[2].kind { return id }
            return UUID()
        }()
        let rows = SidebarListRowBuilder.rows(sections: sections, collapsed: [collectionID, g1ID], isSearching: true)
        XCTAssertEqual(rows.count, 8, "搜索时一律展开")
        XCTAssertTrue(rows.contains { row in
            if case .request(let request, _) = row.kind { return request.name == "C" }
            return false
        })
    }

    func testRowsAreStableAcrossSections() throws {
        // 集合名用 ASCII：`ProjectStore.listCollections` 用 `localizedStandardCompare` 排序，顺序随当前 locale 走
        // （本机 zh_CN 里「甲」<「乙」，CI runner 的 en_US 里「乙」<「甲」）。
        // 这里测的是「行顺序 / 第二个集合的 depth 从 0 重新开始」，不是中文排序，所以用哪种 locale 顺序都一样的名字。
        let first = CollectionGroup(name: "Alpha", items: [.request(request("A1"))])
        let second = CollectionGroup(name: "Beta", items: [.group(group("G", [.request(request("B1"))]))])
        let model = try openProject(makeTemporaryDirectory(), collections: [first, second])
        let rows = SidebarListRowBuilder.rows(sections: model.sidebarSections, collapsed: [], isSearching: false)
        let names: [String] = rows.map { row in
            switch row.kind {
            case .collection(_, let title, _): return title
            case .group(_, let name, _, _, _, _): return name
            case .request(let request, _): return request.name
            }
        }
        // 集合按名称排序（Alpha < Beta，任何 locale 都一致）
        XCTAssertEqual(names, ["Alpha", "A1", "Beta", "G", "B1"])
        XCTAssertEqual(rows.map(\.depth), [0, 1, 0, 1, 2], "第二个集合的集合标题重新从 depth 0 开始")
    }

    // MARK: - GroupMoveMenu：嵌套「移动到分组」子菜单

    func testGroupMoveMenuBuildsNestedTreeInOrder() {
        let b = request("B")
        let g2 = group("子分组 A1", [.request(b)])
        let g1 = group("分组 A", [.request(request("A")), .group(g2)])
        let top2 = group("分组 B", [])
        let collection = CollectionGroup(name: "主集合", items: [.request(request("顶层")), .group(g1), .group(top2)])

        let items = GroupMoveMenu.items(in: collection)
        XCTAssertEqual(items.map(\.name), ["分组 A", "分组 B"], "只列分组、按树顺序，顶层请求不出现")
        XCTAssertEqual(items[0].id, g1.id)
        XCTAssertTrue(items[0].hasChildren)
        XCTAssertEqual(items[0].children.map(\.name), ["子分组 A1"])
        XCTAssertEqual(items[0].children[0].id, g2.id)
        XCTAssertFalse(items[0].children[0].hasChildren, "叶子分组直接是按钮")
        XCTAssertEqual(items[1].id, top2.id)
        XCTAssertFalse(items[1].hasChildren)
        XCTAssertEqual(GroupMoveMenu.count(in: items), 3)
    }

    func testGroupMoveMenuHandlesEmptyAndNilCollection() {
        XCTAssertEqual(GroupMoveMenu.items(in: nil), [])
        XCTAssertEqual(GroupMoveMenu.items(in: CollectionGroup(name: "空", items: [.request(request("A"))])), [])
        XCTAssertEqual(GroupMoveMenu.count(in: []), 0)
    }

    func testGroupMoveMenuDeepNesting() {
        let deep = group("第三层", [])
        let mid = group("第二层", [.group(deep)])
        let top = group("第一层", [.group(mid)])
        let collection = CollectionGroup(name: "主集合", items: [.group(top)])
        let items = GroupMoveMenu.items(in: collection)
        XCTAssertEqual(items.first?.children.first?.children.first?.id, deep.id)
        XCTAssertEqual(GroupMoveMenu.count(in: items), 3)
    }

    // MARK: - AppModel：单父树（同一请求只出现一次）

    func testMoveIntoNestedGroupKeepsSingleOccurrenceAndSidebarRowsShowOnce() throws {
        let a = request("A"), b = request("B")
        let deep = group("深层", [])
        let g1 = group("G1", [.group(deep)])
        let collection = CollectionGroup(name: "主集合", items: [.request(a), .request(b), .group(g1)])
        let model = try openProject(makeTemporaryDirectory(), collections: [collection])
        let collectionID = collection.id

        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertEqual(occurrences(of: a.id, in: model), 1)

        XCTAssertTrue(model.moveRequests(ids: [a.id], intoGroup: deep.id, inCollection: collectionID))
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertEqual(occurrences(of: a.id, in: model), 1, "移到深层分组后侧栏只有一行 A")
        XCTAssertEqual(model.collections.first { $0.id == collectionID }?.pathOfRequest(id: a.id), ["G1", "深层"])
        XCTAssertEqual(model.collections.first { $0.id == collectionID }?.items.first?.request?.id, b.id, "原顶层位置（A）已经移走，只剩 B")

        // 再移回集合顶层：仍只有一份
        XCTAssertTrue(model.moveRequests(ids: [a.id], intoGroup: nil, inCollection: collectionID))
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertEqual(occurrences(of: a.id, in: model), 1)
        XCTAssertEqual(model.collections.first { $0.id == collectionID }?.pathOfRequest(id: a.id), [])
    }

    func testRepeatedMoveIntoSameGroupIsIdempotent() throws {
        let a = request("A")
        let g1 = group("G1", [])
        let collection = CollectionGroup(name: "主集合", items: [.request(a), .group(g1)])
        let model = try openProject(makeTemporaryDirectory(), collections: [collection])

        XCTAssertTrue(model.moveRequests(ids: [a.id], intoGroup: g1.id, inCollection: collection.id))
        let afterFirst = model.collections
        // 第二次移到同一个分组：A 已经在 G1 末尾，再移一次内容完全不变 → 不算改动（false，不记撤销）
        XCTAssertFalse(model.moveRequests(ids: [a.id], intoGroup: g1.id, inCollection: collection.id))
        XCTAssertEqual(model.collections, afterFirst, "重复移动不改树")
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertEqual(occurrences(of: a.id, in: model), 1)
        XCTAssertEqual(model.collections.first { $0.id == collection.id }?.flattenedRequests().filter { $0.request.id == a.id }.count, 1)
        XCTAssertEqual(model.collections.first { $0.id == collection.id }?.group(withID: g1.id)?.items.count, 1, "目标分组里也只有一份")
        // 幂等：分组里只有 A 一条，内容与第一次移动后一致
        XCTAssertNotEqual(model.collections, [], "树还在")
        XCTAssertEqual(afterFirst.first { $0.id == collection.id }?.flattenedRequests().map(\.request.id), [a.id])
    }

    func testGroupRequestsAcrossCollectionsMovesWithoutDuplicates() throws {
        let a = request("A"), b = request("B")
        let first = CollectionGroup(name: "甲集合", items: [.request(a)])
        let second = CollectionGroup(name: "乙集合", items: [.request(b)])
        let model = try openProject(makeTemporaryDirectory(), collections: [first, second])

        // 主项在甲（A），把 A、B 一起包成一个分组 → B 从乙搬进甲，两边都不再留副本
        model.applySelection([a.id, b.id], primary: a.id)
        let groupID = try XCTUnwrap(model.groupRequests(ids: [a.id, b.id], name: "合并组"))
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertEqual(occurrences(of: a.id, in: model), 1)
        XCTAssertEqual(occurrences(of: b.id, in: model), 1)

        let firstAfter = try XCTUnwrap(model.collections.first { $0.id == first.id })
        let secondAfter = try XCTUnwrap(model.collections.first { $0.id == second.id })
        XCTAssertEqual(firstAfter.group(withID: groupID)?.flattenedRequests().map(\.request.id), [a.id, b.id])
        XCTAssertNil(secondAfter.request(withID: b.id), "乙集合里不再有 B")
        XCTAssertEqual(secondAfter.items.count, 0)
    }

    func testGroupRequestsSameCollectionDoesNotDuplicate() throws {
        let a = request("A"), b = request("B"), c = request("C")
        let collection = CollectionGroup(name: "主集合", items: [.request(a), .request(b), .request(c)])
        let model = try openProject(makeTemporaryDirectory(), collections: [collection])

        let groupID = try XCTUnwrap(model.groupRequests(ids: [a.id, c.id], name: "新组"))
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        for id in [a.id, c.id] {
            XCTAssertEqual(occurrences(of: id, in: model), 1)
        }
        XCTAssertEqual(model.collections.first { $0.id == collection.id }?.group(withID: groupID)?.flattenedRequests().map(\.request.id), [a.id, c.id])
        XCTAssertEqual(model.collections.first { $0.id == collection.id }?.flattenedRequests().map(\.request.id), [a.id, c.id, b.id])
    }

    func testUngroupKeepsSingleOccurrence() throws {
        let a = request("A"), b = request("B")
        let inner = group("内", [.request(a)])
        let outer = group("外", [.group(inner), .request(b)])
        let collection = CollectionGroup(name: "主集合", items: [.group(outer)])
        let model = try openProject(makeTemporaryDirectory(), collections: [collection])

        model.applySelection([a.id, b.id], primary: a.id)
        XCTAssertTrue(model.ungroupRequests(ids: [a.id, b.id]))
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertEqual(occurrences(of: a.id, in: model), 1)
        XCTAssertEqual(model.collections.first { $0.id == collection.id }?.flattenedRequests().filter { $0.request.id == a.id }.count, 1)
        XCTAssertEqual(model.collections.first { $0.id == collection.id }?.pathOfRequest(id: a.id), ["外"], "只上移一层")
        XCTAssertEqual(model.collections.first { $0.id == collection.id }?.pathOfRequest(id: b.id), [], "外层的 B 上移到集合顶层")
    }

    func testDuplicateRequestsHaveUniqueIDsAndKeepIntegrity() throws {
        let a = request("A")
        let collection = CollectionGroup(name: "主集合", items: [.request(a)])
        let model = try openProject(makeTemporaryDirectory(), collections: [collection])

        XCTAssertTrue(model.duplicateRequests(ids: [a.id]))
        XCTAssertTrue(model.duplicateRequests(ids: [a.id]))
        let all = model.collections.flatMap { $0.flattenedRequests().map(\.request.id) }
        XCTAssertEqual(all.count, 3, "原请求 + 2 个副本")
        XCTAssertEqual(Set(all).count, 3, "副本 id 各不相同")
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertEqual(occurrences(of: a.id, in: model), 1, "原请求没有变成多份")
    }

    func testUndoRedoAfterGroupAndMoveKeepsSingleParent() throws {
        let a = request("A"), b = request("B")
        let g1 = group("G1", [])
        let collection = CollectionGroup(name: "主集合", items: [.request(a), .request(b), .group(g1)])
        let model = try openProject(makeTemporaryDirectory(), collections: [collection])

        XCTAssertNotNil(model.groupRequests(ids: [a.id], name: "包一层"))
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertTrue(model.moveRequests(ids: [b.id], intoGroup: g1.id, inCollection: collection.id))
        XCTAssertEqual(model.treeIntegrityIssues(), [])

        for _ in 0..<4 {
            model.undo()
            XCTAssertEqual(model.treeIntegrityIssues(), [], "撤销后仍是单父树")
            XCTAssertEqual(occurrences(of: a.id, in: model), 1)
            XCTAssertEqual(occurrences(of: b.id, in: model), 1)
        }
        for _ in 0..<4 {
            model.redo()
            XCTAssertEqual(model.treeIntegrityIssues(), [], "重做后仍是单父树")
            XCTAssertEqual(occurrences(of: a.id, in: model), 1)
            XCTAssertEqual(occurrences(of: b.id, in: model), 1)
        }
    }

    func testDeleteGroupAndUndoKeepIntegrity() throws {
        let a = request("A")
        let inner = group("内", [.request(a)])
        let outer = group("外", [.group(inner)])
        let collection = CollectionGroup(name: "主集合", items: [.group(outer), .request(request("B"))])
        let model = try openProject(makeTemporaryDirectory(), collections: [collection])

        XCTAssertTrue(model.deleteGroup(id: inner.id, inCollection: collection.id))
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertEqual(occurrences(of: a.id, in: model), 0)
        model.undo()
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertEqual(occurrences(of: a.id, in: model), 1, "撤销删除分组后 A 回来且只有一份")
    }

    // MARK: - 导入 / 加载：重复 id 的处理

    private let postmanCollection = """
    {
      "info": {
        "name": "Demo API",
        "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"
      },
      "item": [
        {
          "name": "Users",
          "item": [
            { "name": "List users", "request": { "method": "GET", "url": "https://api.example.com/users" } }
          ]
        },
        { "name": "Ping", "request": { "method": "GET", "url": "https://api.example.com/ping" } }
      ]
    }
    """

    func testImportingSamePostmanFileTwiceGetsFreshIDsAndNoDuplicates() async throws {
        let root = makeTemporaryDirectory()
        let model = AppModel()
        model.openOrCreateProject(at: root)
        let file = root.appendingPathComponent("demo.postman_collection.json")
        try Data(postmanCollection.utf8).write(to: file)

        await model.stagePostmanImport(from: file)
        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertEqual(model.collections.count, 1)

        // 再导入同一份文件：Postman 导入器用稳定派生 id，第二次会拿到一模一样的 id
        await model.stagePostmanImport(from: file)
        XCTAssertTrue(model.confirmImportPreview())
        XCTAssertEqual(model.collections.map(\.name), ["Demo API", "Demo API 2"], "集合名避让重名")
        XCTAssertEqual(model.treeIntegrityIssues(), [], "第二次导入的集合 / 分组 / 请求 id 全部换了新的")

        let ids = model.collections.flatMap { $0.flattenedRequests().map(\.request.id) }
        XCTAssertEqual(ids.count, 4, "两份导入各 2 条请求")
        XCTAssertEqual(Set(ids).count, 4, "请求 id 全项目唯一（不会同一请求挂进两个集合）")
        XCTAssertEqual(Set(model.collections.map(\.id)).count, 2)

        // 落盘后重开项目也读得回两个集合、四条请求
        let reloaded = AppModel()
        reloaded.openOrCreateProject(at: root)
        XCTAssertEqual(reloaded.collections.count, 2)
        XCTAssertEqual(reloaded.collections.flatMap { $0.flattenedRequests().map(\.request.id) }.count, 4)
        XCTAssertEqual(reloaded.treeIntegrityIssues(), [])
    }

    func testLoadingProjectDedupesCollectionsWithSameInnerID() throws {
        let root = makeTemporaryDirectory()
        let sharedID = UUID()
        let first = CollectionGroup(id: sharedID, name: "甲", items: [.request(request("A"))])
        let duplicate = CollectionGroup(id: sharedID, name: "甲 副本", items: [.request(request("X"))])
        try seedProject(root, collections: [first])
        // 手工再塞一个不同文件名、内部 id 相同的集合文件（复制文件 / Git 合并 / 导入撞 id 的后果）
        let collectionsDir = root.appendingPathComponent("collections", isDirectory: true)
        try JSONCoding.encode(duplicate).write(to: collectionsDir.appendingPathComponent("zz-copy.json"))

        let model = AppModel()
        model.openOrCreateProject(at: root)
        XCTAssertEqual(model.collections.count, 1, "同名 id 的集合只保留第一个")
        XCTAssertEqual(model.collections.first?.id, sharedID)
        XCTAssertEqual(model.treeIntegrityIssues(), [])
        XCTAssertTrue(model.warnings.contains { $0.contains("重复") }, "给用户一条提示：\(model.warnings)")
        XCTAssertEqual(model.sidebarSections.count, 1)
    }

    func testLoadingProjectNormalizesDuplicateRequestInFile() throws {
        let root = makeTemporaryDirectory()
        let a = request("A")
        let dup = CollectionGroup(name: "主集合", items: [.request(a), .group(group("G", [.request(a)]))])
        try seedProject(root, collections: [dup])

        let model = AppModel()
        model.openOrCreateProject(at: root)
        XCTAssertEqual(model.treeIntegrityIssues(), [], "加载时归一：同一请求只留第一处")
        XCTAssertEqual(model.sidebarSections.first?.requests.map(\.id), [a.id])
        XCTAssertEqual(occurrences(of: a.id, in: model), 1, "侧栏里 A 只有一行")
        XCTAssertTrue(model.warnings.contains { $0.contains("重复") })
    }

    // MARK: - 分组设置面包屑

    func testScopeBreadcrumbShowsFullPath() throws {
        let deep = group("深", [])
        let mid = group("中", [.group(deep)])
        let outer = group("外", [.group(mid)])
        let collection = CollectionGroup(name: "主集合", items: [.group(outer)])
        let model = try openProject(makeTemporaryDirectory(), collections: [collection])

        XCTAssertEqual(model.scopeBreadcrumb(collectionID: collection.id), "主集合", "集合目标：集合名")
        XCTAssertEqual(model.scopeBreadcrumb(collectionID: collection.id, groupID: outer.id), "主集合 / 外")
        XCTAssertEqual(model.scopeBreadcrumb(collectionID: collection.id, groupID: deep.id), "主集合 / 外 / 中 / 深")
        XCTAssertNil(model.scopeBreadcrumb(collectionID: UUID(), groupID: deep.id))
        XCTAssertNil(model.scopeBreadcrumb(collectionID: collection.id, groupID: UUID()))
    }
}
