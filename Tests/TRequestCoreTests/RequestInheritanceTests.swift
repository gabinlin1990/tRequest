import XCTest
@testable import TRequestCore

/// 集合 / 分组级默认请求头与认证继承（`CollectionGroup.inheritance(forRequestID:)` + `RequestInheritance`）。
final class RequestInheritanceTests: XCTestCase {

    private func header(_ key: String, _ value: String, enabled: Bool = true) -> KeyValueItem {
        KeyValueItem(key: key, value: value, enabled: enabled)
    }

    /// 三层结构：collection → outer → inner → request（另有挂在集合顶层的 topRequest）。
    private struct Tree {
        let collection: CollectionGroup
        let outer: CollectionGroup
        let inner: CollectionGroup
        let topRequest: APIRequest
        let nestedRequest: APIRequest
    }

    private func makeTree() -> Tree {
        let topRequest = APIRequest(name: "顶层请求", method: .get, url: "https://api.test/top")
        let nestedRequest = APIRequest(name: "嵌套请求", method: .get, url: "https://api.test/nested")
        let inner = CollectionGroup(
            name: "内层",
            items: [.request(nestedRequest)],
            variables: [KeyValueItem(key: "innerVar", value: "i")],
            headers: [header("X-Inner", "inner")],
            auth: nil
        )
        let outer = CollectionGroup(
            name: "外层",
            items: [.group(inner)],
            variables: [KeyValueItem(key: "outerVar", value: "o")],
            headers: [header("X-Outer", "outer")],
            auth: .credentialRef("cred-outer")
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.request(topRequest), .group(outer)],
            variables: [KeyValueItem(key: "colVar", value: "c")],
            headers: [header("X-Col", "col")],
            auth: .credentialRef("cred-col")
        )
        return Tree(collection: collection, outer: outer, inner: inner, topRequest: topRequest, nestedRequest: nestedRequest)
    }

    // MARK: - 查找 / 路径

    func testInheritanceReturnsNilForUnknownRequest() {
        let tree = makeTree()
        XCTAssertNil(tree.collection.inheritance(forRequestID: UUID()))
        XCTAssertNil(RequestInheritance.resolve(in: tree.collection, requestID: UUID()))
    }

    func testTopLevelRequestHasNoAncestorGroups() throws {
        let tree = makeTree()
        let inheritance = try XCTUnwrap(tree.collection.inheritance(forRequestID: tree.topRequest.id))
        XCTAssertTrue(inheritance.ancestorGroups.isEmpty, "挂在集合顶层的请求没有祖先分组")
        XCTAssertEqual(inheritance.collection.id, tree.collection.id)
        XCTAssertEqual(inheritance.collection.name, "集合")
        XCTAssertEqual(inheritance.collection.headers?.map(\.key), ["X-Col"])
        XCTAssertEqual(inheritance.collection.variables?.map(\.key), ["colVar"])
        XCTAssertEqual(inheritance.collection.auth, .credentialRef("cred-col"))
    }

    func testNestedRequestAncestorGroupsAreInnerToOuter() throws {
        let tree = makeTree()
        let inheritance = try XCTUnwrap(tree.collection.inheritance(forRequestID: tree.nestedRequest.id))
        XCTAssertEqual(inheritance.ancestorGroups.map(\.name), ["内层", "外层"], "由近到远：直接父分组在前")
        XCTAssertEqual(inheritance.ancestorGroups.map(\.id), [tree.inner.id, tree.outer.id])
        XCTAssertEqual(inheritance.ancestorGroups.first?.variables?.map(\.key), ["innerVar"])
        XCTAssertEqual(inheritance.ancestorGroups.last?.auth, .credentialRef("cred-outer"))
    }

    func testRequestDeepInGroupGetsFullChain() {
        let deep = APIRequest(name: "深", method: .get, url: "https://a")
        let level3 = CollectionGroup(name: "L3", items: [.request(deep)])
        let level2 = CollectionGroup(name: "L2", items: [.group(level3)])
        let level1 = CollectionGroup(name: "L1", items: [.group(level2)])
        let collection = CollectionGroup(name: "C", items: [.group(level1)])
        let inheritance = collection.inheritance(forRequestID: deep.id)
        XCTAssertEqual(inheritance?.ancestorGroups.map(\.name), ["L3", "L2", "L1"])
    }

    // MARK: - 请求头合并

    func testEffectiveHeadersOrderCollectionOuterInnerRequest() {
        let nestedRequest = APIRequest(name: "R", method: .get, url: "https://a")
        let inner = CollectionGroup(name: "内", items: [.request(nestedRequest)], headers: [header("X-Inner", "inner")])
        let outer = CollectionGroup(name: "外", items: [.group(inner)], headers: [header("X-Outer", "outer")])
        let collection = CollectionGroup(name: "C", items: [.group(outer)], headers: [header("X-Col", "col")])
        let inheritance = collection.inheritance(forRequestID: nestedRequest.id)
        XCTAssertNotNil(inheritance)
        let merged = inheritance?.effectiveHeaders(for: nestedRequest) ?? []
        XCTAssertEqual(merged.map(\.key), ["X-Col", "X-Outer", "X-Inner"], "集合 → 外层 → 内层（请求自身无头）")
        XCTAssertEqual(merged.map(\.value), ["col", "outer", "inner"])
    }

    func testSameNameHeaderLaterOverridesCaseInsensitivelyAndKeepsPosition() {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://a",
            headers: [header("X-Own", "req"), header("x-shared", "request")]
        )
        let inner = CollectionGroup(
            name: "内层",
            items: [.request(request)],
            headers: [header("X-Inner", "inner"), header("X-Shared", "inner"), header("X-Off", "innerOff")]
        )
        let outer = CollectionGroup(
            name: "外层",
            items: [.group(inner)],
            headers: [header("X-Outer", "outer"), header("X-Shared", "outer")]
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.group(outer)],
            headers: [
                header("X-Col", "c"),
                header("X-Shared", "collection"),
                header("X-Off", "colOff", enabled: false),
                header("", "no-key"),
                header("X-Col2", "c2")
            ]
        )
        let inheritance = collection.inheritance(forRequestID: request.id)
        let merged = inheritance?.effectiveHeaders(for: request) ?? []
        XCTAssertEqual(
            merged.map(\.key),
            ["X-Col", "x-shared", "X-Col2", "X-Outer", "X-Inner", "X-Off", "X-Own"],
            "同名覆盖保持第一次出现的位置；disabled/空 key 跳过；顺序稳定"
        )
        XCTAssertEqual(merged.map(\.value), ["c", "request", "c2", "outer", "inner", "innerOff", "req"])
        XCTAssertEqual(merged.first(where: { $0.key.caseInsensitiveCompare("x-shared") == .orderedSame })?.id, request.headers[1].id,
                       "覆盖后保留的是请求自己的条目（id 也随之）")
    }

    func testDisabledInheritedHeaderDoesNotOverrideOuter() {
        let request = APIRequest(name: "R", method: .get, url: "https://a")
        let inner = CollectionGroup(
            name: "内层",
            items: [.request(request)],
            headers: [header("X-Shared", "disabled-inner", enabled: false)]
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.group(inner)],
            headers: [header("X-Shared", "collection")]
        )
        let merged = collection.inheritance(forRequestID: request.id)?.effectiveHeaders(for: request) ?? []
        XCTAssertEqual(merged.map(\.value), ["collection"], "内层禁用的同名头不能让外层的生效头消失")
    }

    func testRequestHeaderOverridesInheritedRegardlessOfOrderInRequestList() {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://a",
            headers: [header("X-Shared", "own-first"), header("X-Other", "o"), header("x-shared", "own-last")]
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.request(request)],
            headers: [header("X-Shared", "collection")]
        )
        // 请求自身就写了两次同名：自身列表后写的赢，继承的集合头更低。
        let merged = collection.inheritance(forRequestID: request.id)?.effectiveHeaders(for: request) ?? []
        XCTAssertEqual(merged.map(\.value), ["own-last", "o"])
    }

    func testEmptyKeyAndPlaceholderKeysHandled() {
        let request = APIRequest(
            name: "R",
            method: .get,
            url: "https://a",
            headers: [header("{{hdr}}", "req-{{val}}")]
        )
        let collection = CollectionGroup(
            name: "集合",
            items: [.request(request)],
            headers: [header("  ", "blank"), header("{{hdr}}", "col-{{val}}"), header(" X-Pad ", "padded")]
        )
        let merged = collection.inheritance(forRequestID: request.id)?.effectiveHeaders(for: request) ?? []
        XCTAssertEqual(merged.map(\.key), ["{{hdr}}", " X-Pad "])
        XCTAssertEqual(merged.map(\.value), ["req-{{val}}", "padded"], "占位符头名按原始 key 比较；空 key 跳过")
    }

    func testMergeHeadersIsPureAndDoesNotTouchInputs() {
        let collectionLayer = [header("X-A", "1"), header("X-B", "1")]
        let requestLayer = [header("x-a", "2")]
        let merged = RequestInheritance.mergeHeaders([collectionLayer, requestLayer])
        XCTAssertEqual(merged.map(\.key), ["x-a", "X-B"])
        XCTAssertEqual(merged.map(\.value), ["2", "1"])
        XCTAssertEqual(collectionLayer.map(\.value), ["1", "1"], "输入数组不变")
    }

    // MARK: - 认证继承

    func testEffectiveAuthPrefersRequestOwn() {
        let request = APIRequest(name: "R", method: .get, url: "https://a", auth: .credentialRef("cred-req"))
        let collection = CollectionGroup(name: "C", items: [.request(request)], auth: .credentialRef("cred-col"))
        let inheritance = collection.inheritance(forRequestID: request.id)
        XCTAssertEqual(inheritance?.effectiveAuth(for: request), .credentialRef("cred-req"))
    }

    func testEffectiveAuthFallsBackToNearestGroupThenCollection() {
        let request = APIRequest(name: "R", method: .get, url: "https://a")
        let inner = CollectionGroup(name: "内", items: [.request(request)], auth: .credentialRef("cred-inner"))
        let outer = CollectionGroup(name: "外", items: [.group(inner)], auth: .credentialRef("cred-outer"))
        let collection = CollectionGroup(name: "C", items: [.group(outer)], auth: .credentialRef("cred-col"))
        XCTAssertEqual(collection.inheritance(forRequestID: request.id)?.effectiveAuth(for: request), .credentialRef("cred-inner"),
                       "由近及远：最近的带 auth 的分组优先")

        // 内层没 auth → 用外层
        let noAuthInner = CollectionGroup(name: "内", items: [.request(request)], auth: nil)
        let outer2 = CollectionGroup(name: "外", items: [.group(noAuthInner)], auth: .credentialRef("cred-outer"))
        let collection2 = CollectionGroup(name: "C", items: [.group(outer2)], auth: .credentialRef("cred-col"))
        XCTAssertEqual(collection2.inheritance(forRequestID: request.id)?.effectiveAuth(for: request), .credentialRef("cred-outer"))

        // 分组都没 auth → 用集合
        let plainInner = CollectionGroup(name: "内", items: [.request(request)])
        let plainOuter = CollectionGroup(name: "外", items: [.group(plainInner)])
        let collection3 = CollectionGroup(name: "C", items: [.group(plainOuter)], auth: .credentialRef("cred-col"))
        XCTAssertEqual(collection3.inheritance(forRequestID: request.id)?.effectiveAuth(for: request), .credentialRef("cred-col"))
    }

    func testEffectiveAuthIsNoneWhenNobodyConfiguresIt() {
        let request = APIRequest(name: "R", method: .get, url: "https://a")
        let group = CollectionGroup(name: "G", items: [.request(request)], auth: APIAuthRef.none)
        let collection = CollectionGroup(name: "C", items: [.group(group)], auth: APIAuthRef.none)
        let inheritance = collection.inheritance(forRequestID: request.id)
        XCTAssertEqual(inheritance?.effectiveAuth(for: request), APIAuthRef.none)
        XCTAssertEqual(inheritance?.applying(to: request).auth, APIAuthRef.none)
    }

    // MARK: - applying(to:)

    func testApplyingInheritanceDoesNotMutateOriginalRequest() {
        let request = APIRequest(name: "R", method: .get, url: "https://a", headers: [header("X-Own", "own")])
        let group = CollectionGroup(
            name: "G",
            items: [.request(request)],
            headers: [header("X-Group", "g")],
            auth: .credentialRef("cred-g")
        )
        let collection = CollectionGroup(name: "C", items: [.group(group)], headers: [header("X-Col", "c")])
        let inheritance = collection.inheritance(forRequestID: request.id)
        let effective = inheritance?.applying(to: request) ?? request

        XCTAssertEqual(effective.headers.map(\.key), ["X-Col", "X-Group", "X-Own"])
        XCTAssertEqual(effective.auth, .credentialRef("cred-g"))
        XCTAssertEqual(request.headers.map(\.key), ["X-Own"], "原请求（值类型）不被改")
        XCTAssertEqual(request.auth, APIAuthRef.none)
    }

    func testInheritanceSnapshotIsDetachedFromLaterTreeMutation() {
        let request = APIRequest(name: "R", method: .get, url: "https://a")
        var collection = CollectionGroup(
            name: "C",
            items: [.request(request)],
            headers: [header("X-Col", "before")],
            auth: .credentialRef("cred-before")
        )
        let inheritance = collection.inheritance(forRequestID: request.id)
        collection.headers = [header("X-Col", "after")]
        collection.auth = .credentialRef("cred-after")
        let effective = inheritance?.applying(to: request) ?? request
        XCTAssertEqual(effective.headers.map(\.value), ["before"])
        XCTAssertEqual(effective.auth, .credentialRef("cred-before"))
    }
}
