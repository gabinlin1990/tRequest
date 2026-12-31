import XCTest
@testable import TRequestCore

/// 单父树不变量：集合树里每个分组 / 请求在整棵树（整个项目）里只能出现一次。
/// 覆盖：`treeIntegrityIssues()`（重复请求 / 重复分组 / 分组与请求撞 id / 跨集合重复 / 重复集合）、
/// `normalized()` / `dedupedCollections(_:)`（保留第一处、幂等）、
/// 各 mutation（append / insert / remove / appendGroup / move / groupRequests）不再产生重复、
/// `reidentified()`（导入撞 id 整棵重新发号）、`pathOfGroup(id:)`。
final class CollectionGroupIntegrityTests: XCTestCase {

    // MARK: - 辅助

    private func request(_ name: String, id: UUID = UUID()) -> APIRequest {
        APIRequest(id: id, name: name, method: .get, url: "https://example.com/\(name)")
    }

    private func group(_ name: String, id: UUID = UUID(), _ items: [CollectionItem]) -> CollectionGroup {
        CollectionGroup(id: id, name: name, items: items)
    }

    private func names(_ collection: CollectionGroup) -> [String] {
        collection.flattenedRequests().map { $0.request.name }
    }

    private func count(_ id: UUID, in collection: CollectionGroup) -> Int {
        collection.flattenedRequests().filter { $0.request.id == id }.count
    }

    // MARK: - treeIntegrityIssues

    func testCleanTreeHasNoIntegrityIssues() {
        let collection = CollectionGroup(name: "主集合", items: [
            .request(request("A")),
            .group(group("G1", [.request(request("B")), .group(group("G2", [.request(request("C"))]))])),
            .request(request("D"))
        ])
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
        XCTAssertEqual(CollectionGroup.treeIntegrityIssues(in: [collection]), [])
    }

    func testDuplicateRequestInSameGroupIsReported() {
        let a = request("A")
        let collection = CollectionGroup(name: "主集合", items: [.request(a), .request(a)])
        XCTAssertEqual(collection.treeIntegrityIssues(), [.duplicateRequestID(a.id, count: 2)])
    }

    func testDuplicateRequestAcrossGroupsIsReportedAsMultiParent() {
        let a = request("A")
        let collection = CollectionGroup(name: "主集合", items: [
            .group(group("G1", [.request(a)])),
            .group(group("G2", [.group(group("深层", [.request(a)]))]))
        ])
        XCTAssertEqual(collection.treeIntegrityIssues(), [.duplicateRequestID(a.id, count: 2)])
        XCTAssertEqual(count(a.id, in: collection), 2)
    }

    func testDuplicateGroupIDIsReported() {
        let shared = UUID()
        let g = group("双挂", id: shared, [])
        let collection = CollectionGroup(name: "主集合", items: [.group(g), .group(g)])
        XCTAssertEqual(
            collection.treeIntegrityIssues(),
            [.duplicateGroupID(shared, count: 2)]
        )
    }

    func testNestedGroupReusingCollectionIDIsReported() {
        let collectionID = UUID()
        let collection = CollectionGroup(id: collectionID, name: "主集合", items: [
            .group(group("撞集合", id: collectionID, []))
        ])
        XCTAssertEqual(collection.treeIntegrityIssues(), [.duplicateGroupID(collectionID, count: 2)])
    }

    func testGroupAndRequestSharingIDIsReported() {
        let shared = UUID()
        let collection = CollectionGroup(name: "主集合", items: [
            .request(request("A", id: shared)),
            .group(group("G", id: shared, []))
        ])
        XCTAssertEqual(collection.treeIntegrityIssues(), [.groupAndRequestShareID(shared)])
    }

    func testCrossCollectionDuplicateRequestIsReported() {
        let a = request("A")
        let first = CollectionGroup(name: "集合一", items: [.request(a)])
        let second = CollectionGroup(name: "集合二", items: [.group(group("G", [.request(a)]))])
        XCTAssertEqual(first.treeIntegrityIssues(), [], "单看每个集合都是干净的")
        XCTAssertEqual(
            CollectionGroup.treeIntegrityIssues(in: [first, second]),
            [.duplicateRequestID(a.id, count: 2)],
            "整项目看：同一请求挂在两个集合里"
        )
    }

    func testDuplicateCollectionIDIsReported() {
        let id = UUID()
        let first = CollectionGroup(id: id, name: "重名集合", items: [])
        let second = CollectionGroup(id: id, name: "重名集合 2", items: [])
        XCTAssertEqual(
            CollectionGroup.treeIntegrityIssues(in: [first, second]),
            [.duplicateCollectionID(id, count: 2)]
        )
    }

    // MARK: - normalized / dedupedCollections

    func testNormalizedKeepsFirstOccurrenceAndIsIdempotent() {
        let a = request("A"), b = request("B"), c = request("C")
        let collection = CollectionGroup(name: "主集合", items: [
            .request(a),
            .group(group("G1", [.request(b), .request(a)])),  // A 第二次：丢掉
            .group(group("G2", [.request(c), .request(b)]))   // B 第二次：丢掉
        ])
        let fixed = collection.normalized()
        XCTAssertEqual(fixed.treeIntegrityIssues(), [])
        XCTAssertEqual(names(fixed), ["A", "B", "C"])
        XCTAssertNil(fixed.group(withID: fixed.items[2].group!.id)?.request(withID: b.id), "G2 里的 B 副本被去掉")
        XCTAssertEqual(fixed.normalized(), fixed, "幂等")
        XCTAssertEqual(collection.normalized(), fixed, "原值不动")
    }

    func testNormalizedDropsSecondCopyOfGroupID() {
        let shared = UUID()
        let g = group("双挂", id: shared, [.request(request("A"))])
        let collection = CollectionGroup(name: "主集合", items: [.group(g), .group(g)])
        let fixed = collection.normalized()
        XCTAssertEqual(fixed.treeIntegrityIssues(), [])
        XCTAssertEqual(fixed.items.count, 1)
        XCTAssertEqual(fixed.group(withID: shared)?.name, "双挂")
    }

    func testNormalizedDropsRequestIDCollidingWithGroupID() {
        let shared = UUID()
        let collection = CollectionGroup(name: "主集合", items: [
            .request(request("A", id: shared)),
            .group(group("G", id: shared, []))
        ])
        let fixed = collection.normalized()
        XCTAssertEqual(fixed.treeIntegrityIssues(), [])
        XCTAssertEqual(fixed.items.count, 1, "先出现的请求留下，后出现撞 id 的分组丢掉")
    }

    func testDedupedCollectionsDropsDuplicateCollectionAndCrossDuplicates() {
        let id = UUID()
        let a = request("A")
        let first = CollectionGroup(id: id, name: "集合", items: [.request(a)])
        let duplicateCollection = CollectionGroup(id: id, name: "集合 2", items: [.request(request("X"))])
        let other = CollectionGroup(name: "别的集合", items: [.request(a), .request(request("Y"))])

        let fixed = CollectionGroup.dedupedCollections([first, duplicateCollection, other])
        XCTAssertEqual(fixed.map(\.name), ["集合", "别的集合"], "重复 id 的集合只留第一个")
        XCTAssertEqual(names(fixed[1]), ["Y"], "跨集合重复的 A 只留在第一次出现的集合")
        XCTAssertEqual(CollectionGroup.treeIntegrityIssues(in: fixed), [])
        XCTAssertEqual(CollectionGroup.dedupedCollections(fixed), fixed, "幂等")
    }

    func testDedupedCollectionsIsIdentityOnCleanProject() {
        let collections = [
            CollectionGroup(name: "一", items: [.request(request("A"))]),
            CollectionGroup(name: "二", items: [.group(group("G", [.request(request("B"))]))])
        ]
        XCTAssertEqual(CollectionGroup.dedupedCollections(collections), collections)
    }

    func testTreeIDsCoversCollectionGroupsAndRequests() {
        let a = request("A")
        let g = group("G", [.request(request("B"))])
        let collection = CollectionGroup(name: "主集合", items: [.request(a), .group(g)])
        let ids = collection.treeIDs()
        XCTAssertEqual(ids.count, 4, "集合 + 分组 + 2 条请求")
        XCTAssertTrue(ids.contains(collection.id))
        XCTAssertTrue(ids.contains(g.id))
        XCTAssertTrue(ids.contains(a.id))
        XCTAssertEqual(CollectionGroup.treeIDs(in: [collection]), ids)
    }

    // MARK: - mutation 不再产生重复

    func testAppendRequestTwiceKeepsSingleCopy() {
        let a = request("A")
        var collection = CollectionGroup(name: "主集合", items: [.group(group("G", []))])
        let gid = collection.items[0].group!.id

        XCTAssertTrue(collection.appendRequest(a, toGroup: gid))
        XCTAssertEqual(collection.pathOfRequest(id: a.id), ["G"])

        XCTAssertTrue(collection.appendRequest(a, toGroup: nil), "重复 append 变成移动：移到顶层末尾")
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
        XCTAssertEqual(names(collection), ["A"], "同一请求永远只有一份")
        XCTAssertEqual(collection.pathOfRequest(id: a.id), [])
        XCTAssertTrue(collection.group(withID: gid)?.items.isEmpty ?? false, "原位置被移除")
    }

    func testAppendRequestToMissingGroupDoesNotTouchTree() {
        let a = request("A")
        var collection = CollectionGroup(name: "主集合", items: [.request(a)])
        XCTAssertFalse(collection.appendRequest(a, toGroup: UUID()))
        XCTAssertEqual(names(collection), ["A"])
    }

    func testMoveWithinAndAcrossGroupsNeverDuplicates() {
        let a = request("A"), b = request("B")
        let g1 = group("G1", [.request(a)])
        let g2 = group("G2", [.request(b)])
        var collection = CollectionGroup(name: "主集合", items: [.group(g1), .group(g2)])

        XCTAssertTrue(collection.move(requests: [a.id], intoGroup: g2.id))
        XCTAssertTrue(collection.move(requests: [a.id], intoGroup: g2.id), "同目标重复移动是幂等的（仍返回 true）")
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
        XCTAssertEqual(count(a.id, in: collection), 1)
        XCTAssertEqual(names(collection), ["B", "A"], "第二次移动只是把 A 挪到 G2 末尾")
        XCTAssertTrue(collection.group(withID: g1.id)?.items.isEmpty ?? false)

        XCTAssertTrue(collection.move(requests: [a.id, b.id], intoGroup: nil), "移回顶层")
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
        XCTAssertEqual(names(collection), ["B", "A"], "按树里的先后顺序（G2 里是 B 在前）追加到顶层")
    }

    func testGroupRequestsTwiceDoesNotDuplicate() {
        let a = request("A"), b = request("B")
        var collection = CollectionGroup(name: "主集合", items: [.request(a), .request(b)])

        let created = collection.groupRequests(ids: [a.id], name: "组")
        XCTAssertNotNil(created)
        // 对同一条请求再「新建分组」：只是再包一层（A 被抽出来放进新组），绝不会出现第二份 A
        let nested = collection.groupRequests(ids: [a.id], name: "又来")
        XCTAssertNotNil(nested)
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
        XCTAssertEqual(count(a.id, in: collection), 1)
        XCTAssertEqual(names(collection).filter { $0 == "A" }.count, 1)
        XCTAssertEqual(collection.pathOfRequest(id: a.id)?.last, "又来")
    }

    func testInsertRequestMovesInsteadOfDuplicating() {
        let a = request("A"), b = request("B"), c = request("C")
        var collection = CollectionGroup(name: "主集合", items: [
            .group(group("G", [.request(a)])),
            .request(b),
            .request(c)
        ])

        // A 已在 G 里；插到 B 前面 = 把 A 搬出来（不留 G 里的旧副本）
        XCTAssertTrue(collection.insertRequest(a, before: b.id))
        XCTAssertEqual(names(collection), ["A", "B", "C"])
        XCTAssertEqual(count(a.id, in: collection), 1)
        XCTAssertTrue(collection.group(withID: collection.items[0].group?.id ?? UUID())?.items.isEmpty ?? false)
        XCTAssertEqual(collection.treeIntegrityIssues(), [])

        // 再插到 C 后面
        XCTAssertTrue(collection.insertRequest(a, after: c.id))
        XCTAssertEqual(names(collection), ["B", "C", "A"])
        XCTAssertEqual(count(a.id, in: collection), 1)
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
    }

    func testInsertRequestRejectsSelfTargetAndMissingTarget() {
        let a = request("A"), b = request("B")
        var collection = CollectionGroup(name: "主集合", items: [.request(a), .request(b)])

        XCTAssertFalse(collection.insertRequest(a, before: a.id), "不能插到自己前后")
        XCTAssertEqual(names(collection), ["A", "B"], "树不变")

        let x = request("X")
        XCTAssertFalse(collection.insertRequest(x, before: UUID()), "目标不存在 → 不改树")
        XCTAssertFalse(collection.insertRequest(x, after: UUID()))
        XCTAssertEqual(names(collection), ["A", "B"], "X 没被偷偷塞进来")
    }

    func testRemoveRequestRemovesAllDuplicates() {
        let a = request("A")
        var collection = CollectionGroup(name: "主集合", items: [
            .request(a),
            .group(group("G", [.request(a)]))
        ])
        XCTAssertEqual(collection.treeIntegrityIssues().isEmpty, false, "前提：构造成重复")
        XCTAssertEqual(collection.removeRequest(id: a.id)?.id, a.id)
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
        XCTAssertEqual(names(collection), [])
    }

    func testRemoveGroupRemovesAllDuplicates() {
        let shared = UUID()
        let g = group("双挂", id: shared, [.request(request("A"))])
        var collection = CollectionGroup(name: "主集合", items: [.group(g), .group(g)])
        XCTAssertEqual(collection.removeGroup(id: shared)?.name, "双挂")
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
        XCTAssertTrue(collection.items.isEmpty)
    }

    // MARK: - appendGroup（分组单父 + 防环）

    func testAppendGroupRejectsDuplicateGroupID() {
        let existing = group("已有", [.request(request("A"))])
        var collection = CollectionGroup(name: "主集合", items: [.group(existing)])
        let copy = group("复制品", id: existing.id, [.request(request("B"))])
        XCTAssertFalse(collection.appendGroup(copy, toGroup: nil), "同 id 分组不能挂第二处")
        XCTAssertFalse(collection.appendGroup(copy, toGroup: existing.id), "挂到它自己下面也不行")
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
        XCTAssertEqual(names(collection), ["A"])
    }

    func testAppendGroupRejectsSubtreeIDCollision() {
        let a = request("A")
        var collection = CollectionGroup(name: "主集合", items: [.request(a)])
        // 进来的分组里带着树里已有的请求 id
        let incoming = group("外来", [.request(a), .request(request("B"))])
        XCTAssertFalse(collection.appendGroup(incoming, toGroup: nil))
        XCTAssertEqual(names(collection), ["A"], "整棵拒绝，不会让 A 挂两处")
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
    }

    func testAppendGroupRejectsCollectionOwnID() {
        let collectionID = UUID()
        var collection = CollectionGroup(id: collectionID, name: "主集合", items: [])
        XCTAssertFalse(collection.appendGroup(group("撞集合", id: collectionID, []), toGroup: nil))
        XCTAssertTrue(collection.items.isEmpty)
    }

    func testAppendGroupNormalizesIncomingDuplicates() {
        let a = request("A")
        let incoming = group("外来", [.request(a), .request(a)])
        var collection = CollectionGroup(name: "主集合", items: [])
        XCTAssertTrue(collection.appendGroup(incoming, toGroup: nil))
        XCTAssertEqual(names(collection), ["A"], "进来就重复的只留一份")
        XCTAssertEqual(collection.treeIntegrityIssues(), [])
    }

    func testAppendGroupToMissingParentDoesNotChangeTree() {
        var collection = CollectionGroup(name: "主集合", items: [])
        let incoming = group("外来", [])
        XCTAssertFalse(collection.appendGroup(incoming, toGroup: UUID()))
        XCTAssertTrue(collection.items.isEmpty, "目标分组不存在 → 不改树（旧的 appendGroup 也这样，别把它挂到顶层）")
    }

    // MARK: - reidentified

    func testReidentifiedGivesFreshIDsAndKeepsStructure() {
        let a = request("A")
        let g = group("G", [.request(a), .request(request("B"))])
        let collection = CollectionGroup(name: "主集合", items: [.request(request("C")), .group(g)])
        let originalIDs = collection.treeIDs()

        let fresh = collection.reidentified()
        XCTAssertTrue(originalIDs.isDisjoint(with: fresh.treeIDs()), "整棵树换了一套新 id")
        XCTAssertEqual(fresh.id != collection.id, true)
        XCTAssertEqual(fresh.name, collection.name)
        XCTAssertEqual(names(fresh), ["C", "A", "B"], "结构 / 顺序 / 名字不变")
        XCTAssertEqual(fresh.groupPaths().map(\.title), ["G"])
        XCTAssertEqual(fresh.treeIntegrityIssues(), [])
    }

    func testReidentifiedWithDeterministicGenerator() {
        struct Counter: TreeIDGenerator {
            var next = 0
            mutating func nextID() -> UUID {
                next += 1
                return UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", next))!
            }
        }
        let collection = CollectionGroup(name: "主集合", items: [.request(request("A")), .group(group("G", []))])
        var gen = Counter()
        let fresh = collection.reidentified(using: &gen)
        XCTAssertEqual(fresh.id.uuidString, "00000000-0000-4000-8000-000000000001")
        XCTAssertEqual(gen.next, 3, "集合 + 请求 + 分组 = 3 个新 id")
    }

    // MARK: - pathOfGroup

    func testPathOfGroupTopNestedAndMissing() {
        let inner = group("子分组", [])
        let outer = group("外层", [.group(inner)])
        let collection = CollectionGroup(name: "主集合", items: [.group(outer)])
        XCTAssertEqual(collection.pathOfGroup(id: outer.id), ["外层"])
        XCTAssertEqual(collection.pathOfGroup(id: inner.id), ["外层", "子分组"])
        XCTAssertNil(collection.pathOfGroup(id: UUID()))
        XCTAssertNil(collection.pathOfGroup(id: collection.id), "集合自身不是分组")
    }
}
