import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// GraphQL 结果条接 JSON 树（Data / 完整）：
/// `GraphQLResultTreeSource` 纯逻辑（data 子树为根 / 整包模式 / null・缺失回退 / 键序数字原文 /
/// 宽松 JSON / 非法 JSON / 上限照旧 / 路径与复制）、`AppModel` 懒构建与 Data ↔ 完整 切换、
/// 换响应重置为 Data、i18n 英文无裸中文。全部临时目录 + URLProtocol stub，不弹窗、不连真实网络。
@MainActor
final class GraphQLResultTreeTests: XCTestCase {

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
        HistoryStubURLProtocol.reset()
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        super.tearDown()
    }

    // MARK: - 辅助

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-graphql-tree-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeModel(_ root: URL) -> AppModel {
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        model.openOrCreateProject(at: root)
        return model
    }

    private func makeResponse(headers: [String: String] = ["Content-Type": "application/json"], body: String) -> HTTPResponse {
        let data = Data(body.utf8)
        return HTTPResponse(
            statusCode: 200,
            headers: headers,
            body: try! ResponseBody(data: data),
            durationMs: 3,
            byteCount: data.count,
            finalURL: nil
        )
    }

    private func jsonStub(_ text: String) -> HistoryStubURLProtocol.Stub {
        .init(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data(text.utf8))
    }

    private func waitUntil(timeout: TimeInterval = 4, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func waitForReadyTree(_ model: AppModel, timeout: TimeInterval = 4) async -> JSONTreeDocument? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if case .ready(let document) = model.responseTreeState { return document }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if case .ready(let document) = model.responseTreeState { return document }
        return nil
    }

    private func readyDocument(_ state: ResponseTreeState) -> JSONTreeDocument? {
        if case .ready(let document) = state { return document }
        return nil
    }

    /// 发一个 GraphQL 请求并等响应回来（URLProtocol stub，不连网络）。
    private func sendGraphQL(_ model: AppModel, responseBody: String) async -> Bool {
        model.draftMethod = .post
        model.draftURL = "https://api.test/graphql"
        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "{ user { id name } }"
        HistoryStubURLProtocol.reset(jsonStub(responseBody))
        model.send()
        return await waitUntil { !model.isSending && model.response != nil }
    }

    private func row(_ viewModel: JSONTreeViewModel, path: String) -> JSONTreeRow? {
        viewModel.rows.first { $0.path == path }
    }

    private let sampleResponse = #"""
    {"data":{"user":{"id":"1","name":"Ann"},"list":[1,2,3]},"errors":[{"message":"partial"}]}
    """#

    // MARK: - 纯逻辑：GraphQLResultTreeSource

    func testResolveDataModeRootsTreeAtDataAndCountsSubtreeNodes() throws {
        let (state, mode) = GraphQLResultTreeSource.resolve(responseText: sampleResponse, requestedMode: .data)
        XCTAssertEqual(mode, .data)
        let doc = try XCTUnwrap(readyDocument(state))
        XCTAssertEqual(doc.root.kind, .object)
        XCTAssertEqual(doc.root.members.map(\.key), ["user", "list"], "根是 data 的内容（不含 errors）")
        XCTAssertFalse(doc.isTruncated)
        XCTAssertEqual(doc.nodeCount, 1 + 1 + 1 + 1 + 1 + 3, "data 子树：data 对象 + user 对象 + id + name + list + 3 项 = 8")
    }

    func testResolveFullModeKeepsWholeResponseWithDataUnderDotData() throws {
        let (state, mode) = GraphQLResultTreeSource.resolve(responseText: sampleResponse, requestedMode: .full)
        XCTAssertEqual(mode, .full)
        let doc = try XCTUnwrap(readyDocument(state))
        XCTAssertEqual(doc.root.members.map(\.key), ["data", "errors"])
        XCTAssertEqual(doc.nodeCount, 1 + 8 + 1 + 1 + 1, "整包：根 1 + data 子树 8 + errors 数组 1 + error 对象 1 + message 1 = 12")

        let viewModel = JSONTreeViewModel(document: doc)
        viewModel.expandAll()
        XCTAssertNotNil(row(viewModel, path: "$.data.user.name"), "完整模式路径保留 $.data…")
        XCTAssertNotNil(row(viewModel, path: "$.errors[0].message"))
    }

    func testResolveDataModeFallsBackToFullWhenDataIsNullMissingOrRootNotObject() throws {
        // data: null（典型 GraphQL 错误响应）→ 回退整包
        let nullData = #"{"data":null,"errors":[{"message":"boom"}]}"#
        let (nullState, nullMode) = GraphQLResultTreeSource.resolve(responseText: nullData, requestedMode: .data)
        XCTAssertEqual(nullMode, .full)
        let nullDoc = try XCTUnwrap(readyDocument(nullState))
        XCTAssertEqual(nullDoc.root.members.map(\.key), ["data", "errors"])

        // 没有 data 成员（普通 JSON 对象 / 只有 errors）→ 回退整包
        let missing = #"{"errors":[{"message":"boom"}]}"#
        let (missingState, missingMode) = GraphQLResultTreeSource.resolve(responseText: missing, requestedMode: .data)
        XCTAssertEqual(missingMode, .full)
        XCTAssertEqual(try XCTUnwrap(readyDocument(missingState)).root.members.map(\.key), ["errors"])

        // 顶层不是对象（数组 / 标量）→ 没有 data，整包树照常可用
        let arrayResponse = "[1,2]"
        let (arrayState, arrayMode) = GraphQLResultTreeSource.resolve(responseText: arrayResponse, requestedMode: .data)
        XCTAssertEqual(arrayMode, .full)
        XCTAssertEqual(try XCTUnwrap(readyDocument(arrayState)).root.kind, .array)

        XCTAssertNil(GraphQLResultTreeSource.dataSubtreeDocument(fromResponseText: nullData))
        XCTAssertNil(GraphQLResultTreeSource.dataSubtreeDocument(fromResponseText: missing))
        XCTAssertNil(GraphQLResultTreeSource.dataSubtreeDocument(fromResponseText: arrayResponse))
    }

    func testResolveDataModeHandlesArrayScalarAndFalsyRootData() throws {
        let arrayData = #"{"data":[{"id":1},{"id":2}]}"#
        let (arrayState, arrayMode) = GraphQLResultTreeSource.resolve(responseText: arrayData, requestedMode: .data)
        XCTAssertEqual(arrayMode, .data)
        let arrayDoc = try XCTUnwrap(readyDocument(arrayState))
        XCTAssertEqual(arrayDoc.root.kind, .array)
        XCTAssertEqual(arrayDoc.nodeCount, 1 + 1 + 1 + 1 + 1)
        let arrayViewModel = JSONTreeViewModel(document: arrayDoc)
        arrayViewModel.expandAll()
        XCTAssertNotNil(row(arrayViewModel, path: "$[0].id"), "Data 模式数组根路径从 $ 起")

        // data 是标量（含 false / 0 / 空串）都算有 data，不因假值回退
        for scalar in [#"false"#, "0", #""""#, #""hello""#] {
            let (state, mode) = GraphQLResultTreeSource.resolve(responseText: "{\"data\":\(scalar)}", requestedMode: .data)
            XCTAssertEqual(mode, .data, "data=\(scalar) 应走 Data 模式")
            let doc = try XCTUnwrap(readyDocument(state))
            XCTAssertEqual(doc.nodeCount, 1)
        }
    }

    func testResolveDataModePreservesKeyOrderAndNumberLiterals() throws {
        // 不经过 JSONSerialization：键序、数字原文（1.0 / 1e5）原样保留
        let text = #"{"data":{"z":1.0,"a":1e5,"b":"x"},"extensions":{}}"#
        let doc = try XCTUnwrap(GraphQLResultTreeSource.dataSubtreeDocument(fromResponseText: text))
        XCTAssertEqual(doc.root.members.map(\.key), ["z", "a", "b"])
        XCTAssertEqual(doc.root.members[0].value.scalar, "1.0")
        XCTAssertEqual(doc.root.members[1].value.scalar, "1e5")
    }

    func testResolveDataModeWorksWithLenientJSONAndPropagatesFlag() throws {
        let text = """
        {
          // GraphQL 响应里带了注释（非标准 JSON）
          "data": { "user": { "id": "1", }, },
        }
        """
        let (state, mode) = GraphQLResultTreeSource.resolve(responseText: text, requestedMode: .data)
        XCTAssertEqual(mode, .data)
        let doc = try XCTUnwrap(readyDocument(state))
        XCTAssertTrue(doc.isLenient, "宽松解析标记带进 data 子树")
        XCTAssertEqual(doc.root.members.map(\.key), ["user"])
    }

    func testResolveInvalidJSONIsInvalidForBothModes() {
        for mode in GraphQLResultTreeMode.allCases {
            let (state, effective) = GraphQLResultTreeSource.resolve(responseText: "<html>502</html>", requestedMode: mode)
            XCTAssertEqual(effective, .full)
            guard case .invalid(let line, let column, let message) = state else {
                return XCTFail("应为 .invalid，实际 \(state)")
            }
            XCTAssertEqual(line, 1)
            XCTAssertGreaterThanOrEqual(column, 1)
            XCTAssertFalse(message.isEmpty)
        }
    }

    func testSubtreeStatsCountsOmittedNodesWhenTruncated() throws {
        // 节点上限很小：解析出 data 子树时省略计数按子树重新数（解析时跳过的每棵子树计 1）
        let text = #"{"data":{"a":[1,2,3,4,5],"b":1}}"#
        guard case .success(let fullDoc) = JSONTreeParser.parseStrict(text, maxNodes: 3) else {
            return XCTFail("应解析成功（带省略）")
        }
        XCTAssertTrue(fullDoc.isTruncated)
        let dataDoc = try XCTUnwrap(GraphQLResultTreeSource.dataSubtreeDocument(from: fullDoc))
        XCTAssertEqual(dataDoc.root.kind, .object)
        XCTAssertTrue(dataDoc.isTruncated)
        XCTAssertEqual(dataDoc.nodeCount, GraphQLResultTreeSource.subtreeStats(dataDoc.root).nodes)
        XCTAssertLessThan(dataDoc.nodeCount, fullDoc.nodeCount + 1)
        // 节点上限在整包上生效，Data 模式只是收窄根、不放宽
        XCTAssertLessThanOrEqual(dataDoc.nodeCount, JSONTreeLimits.maxNodes)
    }

    func testDataModeCopyValueAndPathFromViewModel() throws {
        let doc = try XCTUnwrap(GraphQLResultTreeSource.dataSubtreeDocument(fromResponseText: sampleResponse))
        let viewModel = JSONTreeViewModel(document: doc)
        viewModel.expandAll()

        let nameRow = try XCTUnwrap(row(viewModel, path: "$.user.name"))
        XCTAssertEqual(nameRow.id, "$/0/1")
        XCTAssertEqual(viewModel.copyValue(forID: nameRow.id), "Ann", "双击 / 右键复制值照旧")
        let userRow = try XCTUnwrap(row(viewModel, path: "$.user"))
        XCTAssertEqual(viewModel.copyValue(forID: userRow.id), #"{"id":"1","name":"Ann"}"#, "容器复制紧凑 JSON 保键序")
        let listRow = try XCTUnwrap(row(viewModel, path: "$.list"))
        XCTAssertEqual(viewModel.copyValue(forID: listRow.id), "[1,2,3]")

        let fullDoc = try XCTUnwrap(readyDocument(GraphQLResultTreeSource.resolve(responseText: sampleResponse, requestedMode: .full).state))
        let fullViewModel = JSONTreeViewModel(document: fullDoc)
        fullViewModel.expandAll()
        let fullNameRow = try XCTUnwrap(row(fullViewModel, path: "$.data.user.name"))
        XCTAssertEqual(fullNameRow.id, "$/0/0/1")
        XCTAssertEqual(fullViewModel.copyValue(forID: fullNameRow.id), "Ann")
    }

    func testTreeModeTitlesBilingualWithoutCJKInEnglish() {
        L10n.setLanguageOverride(.simplifiedChinese)
        XCTAssertEqual(GraphQLResultTreeMode.allCases.map(\.title), ["Data", "完整"])
        L10n.setLanguageOverride(.english)
        let cjk = CharacterSet(charactersIn: Unicode.Scalar(0x4E00)!...Unicode.Scalar(0x9FFF)!)
        for mode in GraphQLResultTreeMode.allCases {
            XCTAssertNil(mode.title.rangeOfCharacter(from: cjk), "英文 title 不能有中文：\(mode.title)")
            XCTAssertNil(mode.help.rangeOfCharacter(from: cjk), "英文 help 不能有中文：\(mode.help)")
        }
        XCTAssertEqual(GraphQLResultTreeMode.allCases.map(\.title), ["Data", "Full"])
    }

    // MARK: - AppModel：懒构建 / 切换 / 换响应重置

    func testBuildResponseTreeStillRejectsTooLargeBodyInGraphQLDataMode() {
        // > 2 MB 字节：同步拒绝，不读文件
        let big = String(repeating: "a", count: 2 * 1024 * 1024 + 16)
        let tooLargeBody = try! ResponseBody(data: Data(#"{"data":{"s":"\#(big)"}}"#.utf8))
        XCTAssertEqual(
            AppModel.buildResponseTree(body: tooLargeBody, graphQLMode: .data),
            .tooLarge(byteCount: tooLargeBody.byteCount),
            "大响应超 2 MB 的树上限照旧提示（Data 模式不放宽）"
        )

        // 超过 200,000 字符（但 < 2 MB 字节）：读前缀就判 tooLarge
        let longString = String(repeating: "b", count: JSONTreeLimits.maxSourceCharacters)
        let longJSON = #"{"data":{"s":"\#(longString)"}}"#
        XCTAssertLessThan(Data(longJSON.utf8).count, JSONTreeLimits.maxSourceBytes)
        let longBody = try! ResponseBody(data: Data(longJSON.utf8))
        XCTAssertEqual(
            AppModel.buildResponseTree(body: longBody, graphQLMode: .data),
            .tooLarge(byteCount: longBody.byteCount)
        )
    }

    func testBuildResponseTreeWithoutGraphQLModeParsesFullResponse() throws {
        let body = try ResponseBody(data: Data(sampleResponse.utf8))
        let state = AppModel.buildResponseTree(body: body)
        let doc = try XCTUnwrap(readyDocument(state))
        XCTAssertEqual(doc.root.members.map(\.key), ["data", "errors"])
        // graphQLMode == .full 与普通响应同一结果
        XCTAssertEqual(AppModel.buildResponseTree(body: body, graphQLMode: .full), state)
    }

    func testAppModelGraphQLTreeDefaultsToDataAndSwitchesBetweenDataAndFull() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let sent1 = await sendGraphQL(model, responseBody: sampleResponse)
        XCTAssertTrue(sent1)
        XCTAssertTrue(model.responseIsGraphQL)
        model.ensureGraphQLResponseParsed()
        XCTAssertTrue(model.hasGraphQLResultData, "有 data 时结果条才显示 Data / 完整 分段")
        XCTAssertEqual(model.graphQLTreeMode, .data, "换响应后回到默认 Data")

        model.loadResponseTree()
        let tree1 = await waitForReadyTree(model)
        let dataDoc = try XCTUnwrap(tree1)
        XCTAssertEqual(dataDoc.root.members.map(\.key), ["user", "list"], "默认 Data 模式：树根是 data 内容")

        // 切「完整」：重建树，root 变成整包响应
        model.setGraphQLTreeMode(.full)
        XCTAssertEqual(model.graphQLTreeMode, .full)
        let tree2 = await waitForReadyTree(model)
        let fullDoc = try XCTUnwrap(tree2)
        XCTAssertEqual(fullDoc.root.members.map(\.key), ["data", "errors"], "完整模式：整包响应，data 在 $.data 下")

        // 切回 Data
        model.setGraphQLTreeMode(.data)
        let tree3 = await waitForReadyTree(model)
        let backDoc = try XCTUnwrap(tree3)
        XCTAssertEqual(backDoc.root.members.map(\.key), ["user", "list"])
    }

    func testAppModelNewResponseResetsGraphQLTreeModeToData() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let sent2 = await sendGraphQL(model, responseBody: sampleResponse)
        XCTAssertTrue(sent2)
        model.ensureGraphQLResponseParsed()
        model.loadResponseTree()
        let readyData = await waitForReadyTree(model)
        XCTAssertNotNil(readyData)
        model.setGraphQLTreeMode(.full)
        let readyFull = await waitForReadyTree(model)
        XCTAssertNotNil(readyFull)
        XCTAssertEqual(model.graphQLTreeMode, .full)

        // 再发一次（新响应）：树模式回到默认 Data，旧的 full 偏好不带过来
        let sent3 = await sendGraphQL(model, responseBody: #"{"data":{"ping":"pong"}}"#)
        XCTAssertTrue(sent3)
        XCTAssertEqual(model.graphQLTreeMode, .data)
        model.ensureGraphQLResponseParsed()
        model.loadResponseTree()
        let tree4 = await waitForReadyTree(model)
        let doc = try XCTUnwrap(tree4)
        XCTAssertEqual(doc.root.members.map(\.key), ["ping"], "新响应默认按 Data 树展示")
    }

    func testAppModelGraphQLNullDataFallsBackToFullTreeAndHidesModePickerSource() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let body = #"{"data":null,"errors":[{"message":"Cannot query field"}]}"#
        let sent4 = await sendGraphQL(model, responseBody: body)
        XCTAssertTrue(sent4)
        model.ensureGraphQLResponseParsed()
        XCTAssertFalse(model.hasGraphQLResultData, "data 为 null：结果条不显示 Data / 完整 分段")
        XCTAssertEqual(model.graphQLTreeMode, .data, "默认偏好仍是 Data")

        model.loadResponseTree()
        let tree5 = await waitForReadyTree(model)
        let doc = try XCTUnwrap(tree5)
        XCTAssertEqual(doc.root.members.map(\.key), ["data", "errors"], "Data 缺失 / null 自动回退整包树")
        // errors 展示模型照旧
        XCTAssertEqual(model.graphQLResponsePresentation?.tone, .failure)
        XCTAssertEqual(model.graphQLResponsePresentation?.errors.first?.message, "Cannot query field")
    }

    func testAppModelSwitchingModeWhileTreeIdleOnlyRecordsPreference() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let sent5 = await sendGraphQL(model, responseBody: sampleResponse)
        XCTAssertTrue(sent5)
        XCTAssertEqual(model.responseTreeState, .idle, "没切树状前不构建")
        model.setGraphQLTreeMode(.full)
        XCTAssertEqual(model.responseTreeState, .idle, "树没激活只记偏好，不触发解析")
        XCTAssertEqual(model.graphQLTreeMode, .full)

        model.loadResponseTree()
        let tree6 = await waitForReadyTree(model)
        let doc = try XCTUnwrap(tree6)
        XCTAssertEqual(doc.root.members.map(\.key), ["data", "errors"], "首次构建就用记下的完整模式")
    }

    func testAppModelNonGraphQLResponseIgnoresGraphQLTreeMode() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        // 普通 HTTP JSON 响应：responseIsGraphQL == false，即使把偏好拨到 .full 也按普通整包树解析
        model.draftURL = "https://api.test/plain"
        HistoryStubURLProtocol.reset(jsonStub(sampleResponse))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertFalse(model.responseIsGraphQL)
        XCTAssertFalse(model.hasGraphQLResultData)
        model.setGraphQLTreeMode(.full)
        model.loadResponseTree()
        let tree7 = await waitForReadyTree(model)
        let doc = try XCTUnwrap(tree7)
        XCTAssertEqual(doc.root.members.map(\.key), ["data", "errors"])
    }
}
