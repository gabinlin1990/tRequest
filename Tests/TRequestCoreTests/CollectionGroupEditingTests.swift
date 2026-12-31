import XCTest
@testable import TRequestCore

final class CollectionGroupEditingTests: XCTestCase {

    // MARK: - 辅助

    private func request(_ name: String) -> APIRequest {
        APIRequest(name: name, method: .get, url: "https://example.com/\(name)")
    }

    private func group(_ name: String, _ items: [CollectionItem]) -> CollectionGroup {
        CollectionGroup(name: name, items: items)
    }

    private func names(_ collection: CollectionGroup) -> [String] {
        collection.flattenedRequests().map { $0.request.name }
    }

    // MARK: - groupRequests

    func testGroupRequestsAtRootKeepsPositionAndOrder() {
        let a = request("A"), b = request("B"), c = request("C"), d = request("D")
        var collection = CollectionGroup(name: "主集合", items: [.request(a), .request(b), .request(c), .request(d)])

        let created = collection.groupRequests(ids: [b.id, d.id], name: "用户")
        XCTAssertNotNil(created)
        XCTAssertEqual(created?.name, "用户")
        XCTAssertEqual(created?.items.compactMap { $0.request?.name }, ["B", "D"])

        // 新分组插在原 B 的位置（A 后面），C 保持原位
        XCTAssertEqual(collection.items.count, 3)
        XCTAssertEqual(collection.items[0].request?.name, "A")
        XCTAssertEqual(collection.items[1].group?.name, "用户")
        XCTAssertEqual(collection.items[2].request?.name, "C")
        XCTAssertEqual(names(collection), ["A", "B", "D", "C"])
    }

    func testGroupRequestsAcrossLevelsPullsRequestsOutOfGroups() {
        let a = request("A"), b = request("B"), c = request("C"), d = request("D")
        var collection = CollectionGroup(name: "主集合", items: [
            .request(a),
            .group(group("G1", [.request(b), .request(c)])),
            .request(d)
        ])

        let created = collection.groupRequests(ids: [a.id, c.id], name: "新组")
        XCTAssertNotNil(created)
        // 第一个选中项 A 在顶层 index 0 → 新分组放顶层 0
        XCTAssertEqual(collection.items[0].group?.name, "新组")
        XCTAssertEqual(collection.items[0].group?.items.compactMap { $0.request?.name }, ["A", "C"])
        // 老分组 G1 保留，只剩 B
        XCTAssertEqual(collection.items[1].group?.name, "G1")
        XCTAssertEqual(collection.items[1].group?.items.compactMap { $0.request?.name }, ["B"])
        XCTAssertEqual(names(collection), ["A", "C", "B", "D"])
    }

    func testGroupRequestsWhenFirstSelectedIsNested() {
        let a = request("A"), b = request("B"), c = request("C")
        var collection = CollectionGroup(name: "主集合", items: [
            .request(a),
            .group(group("G1", [.request(b), .request(c)]))
        ])

        let created = collection.groupRequests(ids: [b.id], name: "子组")
        XCTAssertNotNil(created)
        // 新分组落在 G1 里面、原来 B 的位置
        XCTAssertEqual(collection.items.count, 2)
        XCTAssertEqual(collection.items[1].group?.name, "G1")
        let g1 = collection.items[1].group
        XCTAssertEqual(g1?.items.count, 2)
        XCTAssertEqual(g1?.items[0].group?.name, "子组")
        XCTAssertEqual(g1?.items[1].request?.name, "C")
        XCTAssertEqual(collection.pathOfRequest(id: b.id), ["G1", "子组"])
        XCTAssertEqual(names(collection), ["A", "B", "C"])
    }

    func testGroupRequestsEmptyNameFallsBackToDefault() {
        let a = request("A")
        var collection = CollectionGroup(name: "主集合", items: [.request(a)])
        let created = collection.groupRequests(ids: [a.id], name: "   ")
        XCTAssertEqual(created?.name, "新建分组")
        XCTAssertEqual(collection.items.first?.group?.name, "新建分组")
    }

    func testGroupRequestsDuplicateNameGetsNumberedSuffix() {
        let a = request("A"), b = request("B")
        var collection = CollectionGroup(name: "主集合", items: [
            .group(group("用户", [.request(a)])),
            .request(b)
        ])
        let first = collection.groupRequests(ids: [b.id], name: "用户")
        XCTAssertEqual(first?.name, "用户 2")
        // 再来一次同名，编号继续往后
        let c = request("C")
        collection.items.append(.request(c))
        let second = collection.groupRequests(ids: [c.id], name: "用户")
        XCTAssertEqual(second?.name, "用户 3")
    }

    func testGroupRequestsAvoidsCollectionNameCollision() {
        let a = request("A")
        var collection = CollectionGroup(name: "主集合", items: [.request(a)])
        let created = collection.groupRequests(ids: [a.id], name: "主集合")
        XCTAssertEqual(created?.name, "主集合 2")
    }

    func testGroupRequestsEmptyOrUnknownIDsReturnsNilAndLeavesTreeUnchanged() {
        let a = request("A")
        let original = CollectionGroup(name: "主集合", items: [.request(a)])
        var collection = original
        XCTAssertNil(collection.groupRequests(ids: [], name: "组"))
        XCTAssertNil(collection.groupRequests(ids: [UUID()], name: "组"))
        XCTAssertEqual(collection, original)
    }

    func testGroupRequestsEmptySourceGroupStaysBehind() {
        let a = request("A")
        var collection = CollectionGroup(name: "主集合", items: [.group(group("空组", [.request(a)]))])
        XCTAssertNotNil(collection.groupRequests(ids: [a.id], name: "新组"))
        // 旧分组保留（变空），新分组嵌在旧分组里（第一个选中项就在旧分组里）
        XCTAssertEqual(collection.items.count, 1)
        let outer = collection.items[0].group
        XCTAssertEqual(outer?.name, "空组")
        XCTAssertEqual(outer?.items.count, 1)
        XCTAssertEqual(outer?.items[0].group?.name, "新组")
        XCTAssertEqual(outer?.items[0].group?.items.compactMap { $0.request?.name }, ["A"])
    }

    // MARK: - move(requests:intoGroup:)

    func testMoveRequestsIntoGroup() {
        let a = request("A"), b = request("B"), c = request("C")
        let target = group("目标", [.request(c)])
        var collection = CollectionGroup(name: "主集合", items: [.request(a), .request(b), .group(target)])

        XCTAssertTrue(collection.move(requests: [a.id], intoGroup: target.id))
        XCTAssertEqual(names(collection), ["B", "C", "A"])
        XCTAssertEqual(collection.pathOfRequest(id: a.id), ["目标"])
        XCTAssertEqual(collection.pathOfRequest(id: b.id), [])
    }

    func testMoveRequestsOutToRootWithNilGroup() {
        let a = request("A"), b = request("B")
        let inner = group("组", [.request(a), .request(b)])
        var collection = CollectionGroup(name: "主集合", items: [.group(inner), .request(request("C"))])

        XCTAssertTrue(collection.move(requests: [b.id], intoGroup: nil))
        // 移到集合顶层末尾（根 items 末尾）
        XCTAssertEqual(collection.items.last?.request?.name, "B")
        XCTAssertEqual(collection.pathOfRequest(id: b.id), [])
        XCTAssertEqual(collection.pathOfRequest(id: a.id), ["组"])
    }

    func testMoveRequestsIntoNestedGroup() {
        let a = request("A")
        let deep = group("深层", [])
        var collection = CollectionGroup(name: "主集合", items: [
            .request(a),
            .group(group("外层", [.group(deep)]))
        ])

        XCTAssertTrue(collection.move(requests: [a.id], intoGroup: deep.id))
        XCTAssertEqual(collection.flattenedRequests().last?.request.name, "A")
        XCTAssertEqual(collection.pathOfRequest(id: a.id), ["外层", "深层"])
    }

    func testMoveRequestsToUnknownGroupReturnsFalseAndKeepsTree() {
        let a = request("A")
        let original = CollectionGroup(name: "主集合", items: [.request(a)])
        var collection = original
        XCTAssertFalse(collection.move(requests: [a.id], intoGroup: UUID()))
        XCTAssertFalse(collection.move(requests: [], intoGroup: nil))
        XCTAssertFalse(collection.move(requests: [UUID()], intoGroup: nil))
        // 集合自己的 id 不是子分组，也不能当目标
        XCTAssertFalse(collection.move(requests: [a.id], intoGroup: collection.id))
        XCTAssertEqual(collection, original)
    }

    func testMoveRequestsMissingIDsIgnoredButKnownOnesMove() {
        let a = request("A")
        let target = group("目标", [])
        var collection = CollectionGroup(name: "主集合", items: [.request(a), .group(target)])
        XCTAssertTrue(collection.move(requests: [a.id, UUID()], intoGroup: target.id))
        XCTAssertEqual(collection.pathOfRequest(id: a.id), ["目标"])
    }

    // MARK: - ungroup

    func testUngroupMovesChildrenToParentLevelAfterGroup() {
        let a = request("A"), b = request("B"), c = request("C"), d = request("D")
        var collection = CollectionGroup(name: "主集合", items: [
            .request(a),
            .group(group("G", [.request(b), .request(c)])),
            .request(d)
        ])
        XCTAssertTrue(collection.ungroup(ids: [b.id]))
        XCTAssertEqual(collection.items.map(\.displayName), ["A", "G", "B", "D"])
        XCTAssertEqual(collection.pathOfRequest(id: b.id), [])
        XCTAssertEqual(collection.pathOfRequest(id: c.id), ["G"])
    }

    func testUngroupNestedMovesOnlyOneLevel() {
        let a = request("A"), b = request("B")
        let inner = group("内层", [.request(b)])
        var collection = CollectionGroup(name: "主集合", items: [
            .group(group("外层", [.request(a), .group(inner)]))
        ])
        XCTAssertTrue(collection.ungroup(ids: [b.id]))
        XCTAssertEqual(collection.pathOfRequest(id: b.id), ["外层"])
        XCTAssertEqual(collection.pathOfRequest(id: a.id), ["外层"])
    }

    func testUngroupMultiplePreservesOrder() {
        let x = request("X"), y = request("Y"), z = request("Z")
        var collection = CollectionGroup(name: "主集合", items: [
            .group(group("G", [.request(x), .request(y), .request(z)]))
        ])
        XCTAssertTrue(collection.ungroup(ids: [x.id, z.id]))
        XCTAssertEqual(collection.items.map(\.displayName), ["G", "X", "Z"])
        XCTAssertEqual(collection.items[0].group?.items.compactMap { $0.request?.name }, ["Y"])
    }

    func testUngroupTopLevelRequestIsNoOp() {
        let a = request("A")
        let original = CollectionGroup(name: "主集合", items: [.request(a)])
        var collection = original
        XCTAssertFalse(collection.ungroup(ids: [a.id]))
        XCTAssertFalse(collection.ungroup(ids: []))
        XCTAssertFalse(collection.ungroup(ids: [UUID()]))
        XCTAssertEqual(collection, original)
    }

    // MARK: - groupPaths

    func testGroupPathsListsNestedGroupsDepthFirst() {
        let g1 = group("用户", [.group(group("管理", []))])
        let g3 = group("订单", [])
        let collection = CollectionGroup(name: "主集合", items: [
            .request(request("A")),
            .group(g1),
            .group(g3)
        ])
        let paths = collection.groupPaths()
        XCTAssertEqual(paths.map(\.names), [["用户"], ["用户", "管理"], ["订单"]])
        XCTAssertEqual(paths.map(\.id), [g1.id, g1.items[0].group!.id, g3.id])
        XCTAssertEqual(paths[1].title, "用户 / 管理")
    }

    func testGroupPathsEmptyWhenNoGroups() {
        let collection = CollectionGroup(name: "主集合", items: [.request(request("A"))])
        XCTAssertTrue(collection.groupPaths().isEmpty)
    }

    // MARK: - 基础增删查 / 改名

    func testRemoveAndInsertRequestInsideNestedGroup() {
        let a = request("A"), b = request("B"), x = request("X")
        var collection = CollectionGroup(name: "主集合", items: [
            .group(group("G", [.request(a), .request(b)]))
        ])
        XCTAssertTrue(collection.insertRequest(x, before: b.id))
        XCTAssertEqual(names(collection), ["A", "X", "B"])
        XCTAssertEqual(collection.removeRequest(id: a.id)?.name, "A")
        XCTAssertEqual(names(collection), ["X", "B"])
        XCTAssertTrue(collection.insertRequest(a, after: b.id))
        XCTAssertEqual(names(collection), ["X", "B", "A"])
        XCTAssertNil(collection.removeRequest(id: UUID()))
    }

    func testAppendRequestToGroupAndRoot() {
        let a = request("A")
        var collection = CollectionGroup(name: "主集合", items: [.group(group("G", []))])
        let gid = collection.items[0].group!.id
        XCTAssertTrue(collection.appendRequest(a, toGroup: gid))
        XCTAssertEqual(collection.pathOfRequest(id: a.id), ["G"])
        XCTAssertTrue(collection.appendRequest(a, toGroup: nil))
        // 单父树：再 append 到顶层 = 把 A 从 G 移到顶层（永远只有一份）
        XCTAssertEqual(names(collection), ["A"])
        XCTAssertEqual(collection.pathOfRequest(id: a.id), [])
        XCTAssertTrue(collection.group(withID: gid)?.items.isEmpty ?? false)
        XCTAssertFalse(collection.appendRequest(a, toGroup: UUID()))
        XCTAssertEqual(names(collection), ["A"], "目标分组不存在时不改树")
    }

    func testRenameGroupForCollectionRootAndNested() {
        let g1 = group("旧名", [.group(group("深层", []))])
        var collection = CollectionGroup(name: "主集合", items: [.group(g1)])

        XCTAssertTrue(collection.renameGroup(id: collection.id, to: " 新集合 "))
        XCTAssertEqual(collection.name, "新集合")

        XCTAssertTrue(collection.renameGroup(id: g1.id, to: "新名"))
        XCTAssertEqual(collection.group(withID: g1.id)?.name, "新名")

        let deepID = g1.items[0].group!.id
        XCTAssertTrue(collection.renameGroup(id: deepID, to: "深层新名"))
        XCTAssertEqual(collection.group(withID: deepID)?.name, "深层新名")

        // 空名 / 同名 / 不存在
        XCTAssertFalse(collection.renameGroup(id: g1.id, to: "   "))
        XCTAssertFalse(collection.renameGroup(id: g1.id, to: "新名"))
        XCTAssertFalse(collection.renameGroup(id: UUID(), to: "别的"))
        XCTAssertEqual(collection.group(withID: g1.id)?.name, "新名")
    }

    func testGroupLookupDoesNotMatchCollectionItself() {
        let collection = CollectionGroup(name: "主集合", items: [.request(request("A"))])
        XCTAssertNil(collection.group(withID: collection.id))
        XCTAssertNil(collection.pathOfRequest(id: UUID()))
    }

    func testAppendGroupAtRootAndNested() {
        var collection = CollectionGroup(name: "主集合")
        let top = group("空分组", [])
        XCTAssertTrue(collection.appendGroup(top, toGroup: nil))
        XCTAssertEqual(collection.items.count, 1)
        XCTAssertEqual(collection.group(withID: top.id)?.name, "空分组")
        XCTAssertTrue(collection.group(withID: top.id)?.items.isEmpty ?? false, "空分组可以单独存在")

        let nested = group("子分组", [])
        XCTAssertTrue(collection.appendGroup(nested, toGroup: top.id))
        XCTAssertNotNil(collection.group(withID: top.id)?.group(withID: nested.id))
        XCTAssertFalse(collection.items.compactMap(\.group?.id).contains(nested.id), "子分组不挂在集合顶层")

        XCTAssertFalse(collection.appendGroup(group("孤儿", []), toGroup: UUID()), "目标分组不存在返回 false")
        XCTAssertEqual(collection.items.count, 1)
    }

    func testAppendGroupToDeepNestedGroup() {
        let middle = group("中层", [])
        let outer = group("外层", [.group(middle)])
        var collection = CollectionGroup(name: "主集合", items: [.group(outer)])
        let deep = group("深层", [])
        XCTAssertTrue(collection.appendGroup(deep, toGroup: middle.id))
        XCTAssertNotNil(collection.group(withID: outer.id)?.group(withID: middle.id)?.group(withID: deep.id))
    }

    func testUniqueGroupNameAvoidsCollectionAndGroupNames() {
        let a = request("A")
        let collection = CollectionGroup(
            name: "用户",
            items: [.request(a), .group(group("新建分组", [.group(group("新建分组 2", []))]))]
        )
        XCTAssertEqual(collection.uniqueGroupName(base: "新建分组"), "新建分组 3", "整棵树里重名（含嵌套）自动续号")
        XCTAssertEqual(collection.uniqueGroupName(base: "  "), "新建分组 3", "空名回退默认名后再按占用续号")
        XCTAssertEqual(collection.uniqueGroupName(base: " 核心 "), "核心", "去首尾空白")
        XCTAssertEqual(collection.uniqueGroupName(base: "用户"), "用户 2", "集合自己的名字也算占用")
    }

    // MARK: - removeGroup（删除分组，递归）

    func testRemoveGroupAtRootRemovesWholeSubtreeAndKeepsSiblings() {
        let a = request("A"), b = request("B"), c = request("C")
        let nested = group("子组", [.request(c)])
        let target = group("要删的组", [.request(b), .group(nested)])
        let keep = group("保留组", [.request(request("D"))])
        var collection = CollectionGroup(name: "主集合", items: [
            .request(a),
            .group(target),
            .group(keep)
        ])

        let removed = collection.removeGroup(id: target.id)
        XCTAssertEqual(removed?.id, target.id)
        XCTAssertEqual(removed?.name, "要删的组")
        XCTAssertEqual(removed?.items.compactMap { $0.request?.name }, ["B"], "连同组内请求一起摘掉")
        XCTAssertEqual(removed?.group(withID: nested.id)?.name, "子组")
        XCTAssertEqual(collection.items.compactMap { $0.request?.name }, ["A"])
        XCTAssertEqual(collection.items.compactMap { $0.group?.name }, ["保留组"])
        XCTAssertNil(collection.group(withID: target.id))
        XCTAssertNil(collection.group(withID: nested.id), "嵌套子分组一起没了")
        XCTAssertNil(collection.request(withID: b.id))
        XCTAssertNil(collection.request(withID: c.id))
        XCTAssertNotNil(collection.group(withID: keep.id))
        XCTAssertEqual(names(collection), ["A", "D"])
    }

    func testRemoveGroupFindsNestedGroupAndUpdatesParent() {
        let a = request("A")
        let deep = group("深层", [.request(a)])
        let middle = group("中层", [.group(deep)])
        let outer = group("外层", [.group(middle), .request(request("B"))])
        var collection = CollectionGroup(name: "主集合", items: [.group(outer)])

        let removed = collection.removeGroup(id: deep.id)
        XCTAssertEqual(removed?.name, "深层")
        XCTAssertNil(collection.group(withID: deep.id))
        XCTAssertNil(collection.request(withID: a.id))
        XCTAssertNotNil(collection.group(withID: outer.id))
        XCTAssertNotNil(collection.group(withID: middle.id))
        XCTAssertEqual(collection.group(withID: middle.id)?.items.isEmpty, true)
        XCTAssertEqual(names(collection), ["B"])
        // 删除深层后外层 / 中层都还在原位
        XCTAssertEqual(collection.items.count, 1)
        XCTAssertEqual(collection.groupPaths().map(\.names), [["外层"], ["外层", "中层"]])
    }

    func testRemoveGroupUnknownIDReturnsNilAndLeavesTreeUnchanged() {
        let a = request("A")
        let g = group("G", [.request(a)])
        let original = CollectionGroup(name: "主集合", items: [.group(g), .request(request("B"))])
        var collection = original
        XCTAssertNil(collection.removeGroup(id: UUID()))
        XCTAssertEqual(collection, original)
        XCTAssertNil(collection.removeGroup(id: collection.id), "只匹配子分组，不匹配集合自身")
        XCTAssertEqual(collection, original)
    }

    func testRemoveGroupOnlyRemovesFirstMatchAndHandlesEmptyGroup() {
        let empty = group("空组", [])
        let twin = group("同名组", [.request(request("X"))])
        var collection = CollectionGroup(name: "主集合", items: [.group(empty), .group(twin)])
        let removed = collection.removeGroup(id: empty.id)
        XCTAssertEqual(removed?.name, "空组")
        XCTAssertEqual(collection.items.compactMap { $0.group?.name }, ["同名组"])
        XCTAssertEqual(names(collection), ["X"])
    }
}
