import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// GraphQL App 接线：编辑模式三选（HTTP / SSE / GraphQL）与草稿保留、发送（JSON body / Content-Type /
/// 变量诊断 / 校验失败）、历史重放 / 载入、响应懒解析与展示模型（data / errors / 非 JSON / 截断）。
/// 全部在临时目录里跑，URLProtocol stub 不连真实网络，不弹窗口。
@MainActor
final class GraphQLAppModelTests: XCTestCase {

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        HistoryStubURLProtocol.reset()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-graphql-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeModel(_ root: URL) -> AppModel {
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        model.openOrCreateProject(at: root)
        return model
    }

    private func openProject(_ root: URL, requests: [APIRequest]) throws -> AppModel {
        var store = try ProjectStore.createProject(at: root, name: "graphql-test", initGit: false)
        try store.save(collection: CollectionGroup(name: "集合", items: requests.map { .request($0) }))
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        model.openOrCreateProject(at: root)
        return model
    }

    private func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @escaping () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// 从 stub 捕获的 URLRequest 里取请求体文本（URLSession 可能把 httpBody 转成 httpBodyStream）。
    private func requestBodyText(_ request: URLRequest?) -> String {
        guard let request else { return "" }
        if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let size = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: size)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func jsonStub(_ text: String, status: Int = 200) -> HistoryStubURLProtocol.Stub {
        .init(statusCode: status, headers: ["Content-Type": "application/json"], body: Data(text.utf8))
    }

    // MARK: - 纯逻辑：编辑模式映射

    func testEditorModeResolveAndFieldsAreMutuallyExclusive() {
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: false, requestMode: .http), .http)
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: false, requestMode: .sse), .sse)
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: true, requestMode: .http), .graphql)
        // graphQL 优先于 requestMode（手改出来的 sse + graphQL 也算 GraphQL 模式）
        XCTAssertEqual(RequestEditorMode.resolve(graphQLEnabled: true, requestMode: .sse), .graphql)

        let http = RequestEditorMode.fields(for: .http)
        XCTAssertEqual(http.requestMode, .http)
        XCTAssertFalse(http.graphQLEnabled)
        let sse = RequestEditorMode.fields(for: .sse)
        XCTAssertEqual(sse.requestMode, .sse)
        XCTAssertFalse(sse.graphQLEnabled)
        let graphql = RequestEditorMode.fields(for: .graphql)
        XCTAssertEqual(graphql.requestMode, .http, "GraphQL 模式不写 requestMode=sse（互斥）")
        XCTAssertTrue(graphql.graphQLEnabled)
        XCTAssertEqual(RequestEditorMode.allCases.map(\.displayName), ["HTTP", "SSE", "GraphQL", "WebSocket"])
    }

    // MARK: - 纯逻辑：响应展示模型

    func testPresentationSuccessShowsGreenDataAndPrettyJSON() {
        let parsed = GraphQLResponseParser.parse(jsonText: #"{"data":{"hello":"world","n":1}}"#)
        let presentation = GraphQLResponsePresentation(response: parsed)
        XCTAssertEqual(presentation.tone, .success)
        XCTAssertEqual(presentation.headline, "GraphQL data 正常")
        XCTAssertNil(presentation.detail)
        XCTAssertTrue(presentation.errors.isEmpty)
        let dataText = presentation.dataText ?? ""
        XCTAssertTrue(dataText.contains("\"hello\": \"world\""), dataText)
        XCTAssertFalse(presentation.isTruncated)
    }

    func testPresentationErrorsWithPartialDataKeepsData() {
        let parsed = GraphQLResponseParser.parse(jsonText: #"""
        {"data":{"user":{"id":"1","name":null}},"errors":[{"message":"name 字段解析失败"}]}
        """#)
        let presentation = GraphQLResponsePresentation(response: parsed)
        XCTAssertEqual(presentation.tone, .failure)
        XCTAssertEqual(presentation.headline, "GraphQL errors（1 条）")
        XCTAssertEqual(presentation.detail, "data 仍有部分结果")
        XCTAssertEqual(presentation.errors.map(\.message), ["name 字段解析失败"])
        XCTAssertNotNil(presentation.dataText, "errors 响应里的 data 仍可查看")
        XCTAssertTrue(presentation.errors[0].meta.isEmpty)
    }

    func testPresentationErrorsWithoutDataAndWithLocationsAndPath() {
        let parsed = GraphQLResponseParser.parse(jsonText: #"""
        {"data":null,"errors":[
          {"message":"Unknown field","locations":[{"line":2,"column":3}],"path":["users",0,"name"]},
          {"message":"没有位置"}
        ]}
        """#)
        let presentation = GraphQLResponsePresentation(response: parsed)
        XCTAssertEqual(presentation.tone, .failure)
        XCTAssertEqual(presentation.headline, "GraphQL errors（2 条）")
        XCTAssertEqual(presentation.detail, "没有 data")
        XCTAssertNil(presentation.dataText)
        XCTAssertEqual(presentation.errors[0].meta, "第 2 行第 3 列 · users[0].name")
        XCTAssertEqual(presentation.errors[1].meta, "")
        XCTAssertEqual(presentation.errors.map(\.id), [0, 1])
    }

    func testPresentationNonJSONAndEmptyBodyAreNeutral() {
        let html = GraphQLResponsePresentation(response: GraphQLResponseParser.parse(jsonText: "<html>502</html>"))
        XCTAssertEqual(html.tone, .neutral)
        XCTAssertEqual(html.headline, "GraphQL 响应无法解析")
        XCTAssertTrue(html.detail?.contains("不是合法 JSON") ?? false, html.detail ?? "")
        XCTAssertNil(html.dataText)
        XCTAssertTrue(html.errors.isEmpty)

        let empty = GraphQLResponsePresentation(response: GraphQLResponseParser.parse(jsonText: ""))
        XCTAssertEqual(empty.tone, .neutral)
        XCTAssertEqual(empty.detail, "响应体为空")
    }

    func testPresentationValidJSONWithoutDataOrErrorsIsNeutral() {
        let presentation = GraphQLResponsePresentation(response: GraphQLResponseParser.parse(jsonText: #"{"ok":true}"#))
        XCTAssertEqual(presentation.tone, .neutral)
        XCTAssertEqual(presentation.headline, "响应里没有 data / errors")
        XCTAssertNil(presentation.detail)
        XCTAssertNil(presentation.dataText)
    }

    func testPresentationTruncatedAppendsNote() {
        let parsed = GraphQLResponseParser.parse(jsonText: #"{"data":{"a":1}}"#)
        let success = GraphQLResponsePresentation(response: parsed, isTruncated: true)
        XCTAssertEqual(success.tone, .success)
        XCTAssertTrue(success.isTruncated)
        XCTAssertEqual(success.detail, GraphQLResponsePresentation.truncationNote)

        let truncatedInvalid = GraphQLResponsePresentation(
            response: GraphQLResponseParser.parse(jsonText: #"{"data":{"a":"#),
            isTruncated: true
        )
        XCTAssertEqual(truncatedInvalid.tone, .neutral)
        XCTAssertTrue(truncatedInvalid.detail?.contains(GraphQLResponsePresentation.truncationNote) ?? false,
                      truncatedInvalid.detail ?? "")
    }

    func testPathStringFormatting() {
        XCTAssertEqual(GraphQLResponsePresentation.pathString([.key("user"), .key("name")]), "user.name")
        XCTAssertEqual(GraphQLResponsePresentation.pathString([.key("users"), .index(0), .key("name")]), "users[0].name")
        XCTAssertEqual(GraphQLResponsePresentation.pathString([.index(2), .key("id")]), "[2].id")
        XCTAssertEqual(GraphQLResponsePresentation.pathString([]), "")
        let error = GraphQLError(
            message: "bad",
            locations: [GraphQLErrorLocation(line: 1, column: 2), GraphQLErrorLocation(line: 4, column: 5)],
            path: [.key("a"), .index(1)]
        )
        XCTAssertEqual(GraphQLResponsePresentation.meta(for: error), "第 1 行第 2 列，第 4 行第 5 列 · a[1]")
    }

    // MARK: - 草稿：读写 / 模式切换不丢 / 自动保存

    func testGraphQLDraftFieldsProduceModelWithHTTPMode() {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        XCTAssertFalse(model.draftGraphQLEnabled)
        XCTAssertNil(model.draftRequest().graphQL)
        XCTAssertEqual(model.draftRequest().requestMode, .http)

        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "query Q { hello }"
        model.draftGraphQLVariables = #"{"id":"1"}"#
        model.draftGraphQLOperationName = "Q"
        let request = model.draftRequest()
        XCTAssertEqual(request.graphQL, GraphQLRequest(query: "query Q { hello }", variables: #"{"id":"1"}"#, operationName: "Q"))
        XCTAssertEqual(request.requestMode, .http, "GraphQL 与 SSE 互斥：requestMode 归 .http")
    }

    func testModeSwitchingKeepsBodyAndGraphQLDrafts() {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftBodyKind = .json
        model.draftBodyText = #"{"keep":"me"}"#
        model.draftGraphQLQuery = "query Draft { me }"
        model.draftGraphQLVariables = #"{"a":1}"#
        model.draftGraphQLOperationName = "Draft"

        // HTTP → GraphQL：body 草稿保留但 draftRequest 带 graphQL（Core 发送忽略 body）
        let graphqlFields = RequestEditorMode.fields(for: .graphql)
        model.draftRequestMode = graphqlFields.requestMode
        model.draftGraphQLEnabled = graphqlFields.graphQLEnabled
        XCTAssertNotNil(model.draftRequest().graphQL)
        XCTAssertEqual(model.draftRequest().body, .raw(text: #"{"keep":"me"}"#, contentType: "application/json"))

        // GraphQL → SSE：graphQL 清空、请求体不丢（内存草稿）
        let sseFields = RequestEditorMode.fields(for: .sse)
        model.draftRequestMode = sseFields.requestMode
        model.draftGraphQLEnabled = sseFields.graphQLEnabled
        XCTAssertNil(model.draftRequest().graphQL)
        XCTAssertEqual(model.draftRequest().requestMode, .sse)
        XCTAssertEqual(model.draftBody(), .raw(text: #"{"keep":"me"}"#, contentType: "application/json"))

        // SSE → GraphQL：GraphQL 草稿还在
        model.draftRequestMode = graphqlFields.requestMode
        model.draftGraphQLEnabled = graphqlFields.graphQLEnabled
        XCTAssertEqual(model.draftRequest().graphQL?.query, "query Draft { me }")
        XCTAssertEqual(model.draftRequest().graphQL?.variables, #"{"a":1}"#)
        XCTAssertEqual(model.draftRequest().graphQL?.operationName, "Draft")

        // 回到 HTTP：原 body 还在、graphQL 不写
        let httpFields = RequestEditorMode.fields(for: .http)
        model.draftRequestMode = httpFields.requestMode
        model.draftGraphQLEnabled = httpFields.graphQLEnabled
        XCTAssertNil(model.draftRequest().graphQL)
        XCTAssertEqual(model.draftRequest().body, .raw(text: #"{"keep":"me"}"#, contentType: "application/json"))
    }

    func testGraphQLDraftAutosavesToDiskAndReopens() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftName = "GraphQL 请求"
        model.draftMethod = .post
        model.draftURL = "https://api.example/graphql"
        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "query Q { hello }"
        model.draftGraphQLVariables = #"{"id":"1"}"#
        model.draftGraphQLOperationName = "Q"
        model.draftBodyKind = .json
        model.draftBodyText = #"{"legacy":true}"#
        model.scheduleAutosave()

        let saved = await waitUntil {
            model.collections.first?.request(withID: model.draftID)?.graphQL?.operationName == "Q"
        }
        XCTAssertTrue(saved, "GraphQL 草稿应自动保存进集合")

        let reopened = makeModel(root)
        reopened.selectOnly(model.draftID)
        XCTAssertTrue(reopened.draftGraphQLEnabled, "重开的 GraphQL 请求回 GraphQL 模式")
        XCTAssertEqual(reopened.draftGraphQLQuery, "query Q { hello }")
        XCTAssertEqual(reopened.draftGraphQLVariables, #"{"id":"1"}"#)
        XCTAssertEqual(reopened.draftGraphQLOperationName, "Q")
        XCTAssertEqual(reopened.draftRequestMode, .http, "GraphQL 请求不写 requestMode=sse")
        // 落盘时保留的 body 草稿也能读回（切回 HTTP 不丢）
        XCTAssertEqual(reopened.draftBody(), .raw(text: #"{"legacy":true}"#, contentType: "application/json"))

        // 切回 HTTP 保存：graphQL 键消失、body 仍保留
        reopened.draftGraphQLEnabled = false
        reopened.scheduleAutosave()
        let cleared = await waitUntil {
            reopened.collections.first?.request(withID: model.draftID)?.graphQL == nil
        }
        XCTAssertTrue(cleared, "切回 HTTP 后 graphQL 应清空并落盘")
        let third = makeModel(root)
        third.selectOnly(model.draftID)
        XCTAssertFalse(third.draftGraphQLEnabled)
        XCTAssertEqual(third.draftBody(), .raw(text: #"{"legacy":true}"#, contentType: "application/json"))
        XCTAssertNil(third.draftRequest().graphQL)
    }

    func testDraftVariableHintScansGraphQLFieldsAndIgnoresBody() {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftBodyKind = .json
        model.draftBodyText = #"{"x":"{{bodyVar}}"}"#
        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "query Q($id: ID!) { user(id: $id) { n } } # {{queryVar}}"
        model.draftGraphQLVariables = #"{"id":"{{varsVar}}"}"#
        model.draftGraphQLOperationName = "{{opVar}}"
        model.refreshVariableHintNow()

        let hint = model.draftVariableHint ?? ""
        XCTAssertTrue(hint.contains("queryVar"), hint)
        XCTAssertTrue(hint.contains("varsVar"), hint)
        XCTAssertTrue(hint.contains("opVar"), hint)
        XCTAssertFalse(hint.contains("bodyVar"), "GraphQL 模式诊断扫 query/variables/operationName，不扫 body：\(hint)")

        // 给了请求级变量后不再提示
        model.draftVariables = [
            KeyValueItem(key: "queryVar", value: "q"),
            KeyValueItem(key: "varsVar", value: "v"),
            KeyValueItem(key: "opVar", value: "o")
        ]
        model.refreshVariableHintNow()
        XCTAssertNil(model.draftVariableHint)
    }

    // MARK: - 发送

    func testSendGraphQLRequestSendsJSONBodyAutoContentTypeAndRecordsHistory() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftMethod = .post
        model.draftURL = "https://api.test/graphql"
        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "query Q($id: ID!) { user(id: $id) { name } }"
        model.draftGraphQLVariables = #"{"id": "{{userId}}"}"#
        model.draftGraphQLOperationName = "Q"
        model.draftVariables = [KeyValueItem(key: "userId", value: "42")]

        HistoryStubURLProtocol.reset(jsonStub(#"{"data":{"user":{"name":"Ada"}}}"#))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "GraphQL 请求应发送完成")
        XCTAssertNil(model.responseError)

        let sent = try XCTUnwrap(HistoryStubURLProtocol.requests.first)
        XCTAssertEqual(sent.httpMethod, "POST")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/json",
                       "没手写 Content-Type 时自动补 application/json")
        let body = requestBodyText(sent)
        XCTAssertTrue(body.contains(#""query":"query Q($id: ID!) { user(id: $id) { name } }""#), body)
        XCTAssertTrue(body.contains(#""variables":{"id":"42"}"#), "variables 经变量解析并压缩：\(body)")
        XCTAssertTrue(body.contains(#""operationName":"Q""#), body)

        // 历史快照存的是 GraphQL 请求
        let entry = try XCTUnwrap(model.historyEntries.first)
        XCTAssertEqual(entry.request.graphQL, GraphQLRequest(
            query: "query Q($id: ID!) { user(id: $id) { name } }",
            variables: #"{"id": "{{userId}}"}"#,
            operationName: "Q"
        ))

        // 响应懒解析：解析前没有结果；调一次才有
        XCTAssertTrue(model.responseIsGraphQL)
        XCTAssertNil(model.graphQLResponsePresentation, "GraphQL 响应解析是按需的，不自动算")
        model.ensureGraphQLResponseParsed()
        let presentation = try XCTUnwrap(model.graphQLResponsePresentation)
        XCTAssertEqual(presentation.tone, .success)
        XCTAssertEqual(presentation.headline, "GraphQL data 正常")
        XCTAssertTrue(presentation.dataText?.contains("Ada") ?? false)

        // 同一响应再调一次：命中缓存（同一份结果）
        model.ensureGraphQLResponseParsed()
        XCTAssertEqual(model.graphQLResponsePresentation, presentation)
    }

    func testSendGraphQLPreservesExplicitContentTypeAndIgnoresBody() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftMethod = .post
        model.draftURL = "https://api.test/graphql"
        model.draftHeaders = [KeyValueItem(key: "Content-Type", value: "application/json; charset=utf-8")]
        model.draftBodyKind = .json
        model.draftBodyText = #"{"should":"be ignored"}"#
        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "{ ping }"

        HistoryStubURLProtocol.reset(jsonStub(#"{"data":{"ping":"pong"}}"#))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)

        let sent = try XCTUnwrap(HistoryStubURLProtocol.requests.first)
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Content-Type"), "application/json; charset=utf-8",
                       "显式 Content-Type 保留、不被默认头覆盖")
        let body = requestBodyText(sent)
        XCTAssertTrue(body.contains(#""query":"{ ping }""#), body)
        XCTAssertFalse(body.contains("should"), "GraphQL 模式忽略 request.body：\(body)")
    }

    func testSendGraphQLInvalidVariablesFailsPreparation() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftMethod = .post
        model.draftURL = "https://api.test/graphql"
        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "{ ping }"
        model.draftGraphQLVariables = #"{"id": }"#

        HistoryStubURLProtocol.reset(jsonStub(#"{"data":{"ping":"pong"}}"#))
        model.send()
        let failed = await waitUntil { !model.isSending && model.responseError != nil }
        XCTAssertTrue(failed)
        let error = model.responseError ?? ""
        XCTAssertTrue(error.contains("GraphQL variables"), error)
        XCTAssertTrue(HistoryStubURLProtocol.requests.isEmpty, "准备失败不发出请求")
        XCTAssertNil(model.response)
        XCTAssertNotNil(model.historyEntries.first?.errorMessage, "准备失败照记一条失败历史")
    }

    func testGraphQLErrorsResponsePresentationAfterSend() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftMethod = .post
        model.draftURL = "https://api.test/graphql"
        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "{ user }"

        HistoryStubURLProtocol.reset(jsonStub(#"""
        {"data":null,"errors":[{"message":"Cannot query field","locations":[{"line":1,"column":3}],"path":["user"]}]}
        """#))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        model.ensureGraphQLResponseParsed()
        let presentation = try XCTUnwrap(model.graphQLResponsePresentation)
        XCTAssertEqual(presentation.tone, .failure)
        XCTAssertEqual(presentation.headline, "GraphQL errors（1 条）")
        XCTAssertEqual(presentation.detail, "没有 data")
        XCTAssertEqual(presentation.errors.first?.message, "Cannot query field")
        XCTAssertEqual(presentation.errors.first?.meta, "第 1 行第 3 列 · user")
    }

    // MARK: - 历史重放 / 载入 / 路由

    func testReplayAndLoadGraphQLHistoryEntry() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftMethod = .post
        model.draftURL = "https://api.test/graphql"
        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "query Replay { hello }"
        model.draftGraphQLVariables = #"{"n":1}"#
        model.draftGraphQLOperationName = "Replay"

        HistoryStubURLProtocol.reset(jsonStub(#"{"data":{"hello":"world"}}"#))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        let entry = try XCTUnwrap(model.historyEntries.first)

        // 重放：不带请求体草稿、直接把历史快照的 GraphQL 请求再发一次
        model.draftGraphQLEnabled = false
        model.draftGraphQLQuery = ""
        HistoryStubURLProtocol.reset(jsonStub(#"{"data":{"hello":"again"}}"#))
        XCTAssertTrue(model.replayHistoryEntry(id: entry.id))
        let replayed = await waitUntil { model.historyEntries.count == 2 && !model.isSending }
        XCTAssertTrue(replayed, "重放 GraphQL 历史应完成并记新历史")
        XCTAssertEqual(HistoryStubURLProtocol.requests.count, 1)
        let sentBody = requestBodyText(HistoryStubURLProtocol.requests.first)
        XCTAssertTrue(sentBody.contains(#""query":"query Replay { hello }""#), sentBody)
        XCTAssertTrue(sentBody.contains(#""operationName":"Replay""#), sentBody)
        XCTAssertEqual(HistoryStubURLProtocol.requests.first?.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertTrue(model.responseIsGraphQL, "重放 GraphQL 请求的响应也按 GraphQL 展示")

        // 载入到编辑器：作为新请求，GraphQL 模式与字段原样回来
        let createdID = try XCTUnwrap(model.loadHistoryEntryIntoEditor(id: entry.id))
        XCTAssertNotEqual(createdID, entry.request.id)
        XCTAssertTrue(model.draftGraphQLEnabled)
        XCTAssertEqual(model.draftGraphQLQuery, "query Replay { hello }")
        XCTAssertEqual(model.draftGraphQLVariables, #"{"n":1}"#)
        XCTAssertEqual(model.draftGraphQLOperationName, "Replay")
        XCTAssertEqual(model.draftMethod, .post)
        XCTAssertEqual(model.draftURL, "https://api.test/graphql")
    }

    func testGraphQLRoutesToHTTPSendEvenWhenRequestModeIsSSE() async throws {
        let root = makeTemporaryDirectory()
        // 手改过的请求：requestMode = .sse 且带 graphQL（Core 约定 graphQL 优先）→ App 也应走普通发送
        let request = APIRequest(
            name: "混写请求",
            method: .post,
            url: "https://api.test/graphql",
            requestMode: .sse,
            graphQL: GraphQLRequest(query: "{ ping }")
        )
        let model = try openProject(root, requests: [request])
        model.selectOnly(request.id)
        HistoryStubURLProtocol.reset(jsonStub(#"{"data":{"ping":"pong"}}"#))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "graphQL 优先于 requestMode：走普通 HTTP 发送")
        XCTAssertNil(model.sseStream, "不应起 SSE 事件流")
        XCTAssertEqual(HistoryStubURLProtocol.requests.count, 1)
        XCTAssertTrue(model.responseIsGraphQL)
        let sentBody = requestBodyText(HistoryStubURLProtocol.requests.first)
        XCTAssertTrue(sentBody.contains(#""query":"{ ping }""#), sentBody)
    }

    func testNonGraphQLResponseDoesNotShowGraphQLPresentation() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftMethod = .get
        model.draftURL = "https://api.test/plain"
        HistoryStubURLProtocol.reset(jsonStub(#"{"data":{"x":1}}"#))
        model.send()
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished)
        XCTAssertFalse(model.responseIsGraphQL)
        model.ensureGraphQLResponseParsed()
        XCTAssertNil(model.graphQLResponsePresentation, "普通 HTTP 响应不解析 GraphQL 结果条")
    }
}
