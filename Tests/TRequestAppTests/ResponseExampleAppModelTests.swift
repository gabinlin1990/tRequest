import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// 保存的响应示例：`AppModel.saveDraftResponseExample` / `deleteResponseExample` / `renameResponseExample` /
/// `selectResponseExample`（持久化、撤销、禁用原因、淘汰），以及 `ResponseExamplePresentation` 的展示格式化。
/// 全部在临时目录里跑，URLProtocol stub 不连真实网络，不弹窗口。
@MainActor
final class ResponseExampleAppModelTests: XCTestCase {

    override func setUp() {
        L10n.setLanguageOverride(.simplifiedChinese)
        super.setUp()
        HistoryStubURLProtocol.reset()
    }

    override func tearDown() {
        L10n.setLanguageOverride(nil)
        super.tearDown()
    }

    private func makeTemporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trequest-app-example-tests-\(UUID().uuidString)", isDirectory: true)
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
        let store = try ProjectStore.createProject(at: root, name: "example-test", initGit: false)
        try store.save(collection: CollectionGroup(name: "集合", items: requests.map { .request($0) }))
        let model = AppModel()
        model.urlSessionConfiguration = HistoryStubURLProtocol.makeConfiguration()
        model.openOrCreateProject(at: root)
        return model
    }

    private func waitUntil(timeout: TimeInterval = 4, _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    /// 发一次请求拿到响应（默认 JSON 200）。
    private func sendAndWait(
        _ model: AppModel,
        stub: HistoryStubURLProtocol.Stub = .init(
            statusCode: 200,
            headers: ["Content-Type": "application/json", "Set-Cookie": "sid=secret", "X-Trace": "t-1"],
            body: Data("{\"id\":1,\"name\":\"Ada\"}".utf8)
        )
    ) async {
        HistoryStubURLProtocol.reset(stub)
        model.send()
        let done = await waitUntil { !model.isSending && (model.response != nil || model.responseError != nil) }
        XCTAssertTrue(done, "请求应完成")
    }

    // MARK: - saveDraftResponseExample

    func testSaveStoresExampleOnDraftPersistsToCollectionAndReopens() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftName = "列用户"
        model.draftURL = "https://api.test/users?api_key=abc123&page=2"
        model.draftMethod = .post
        await sendAndWait(model)
        XCTAssertNotNil(model.response)
        XCTAssertNil(model.responseExampleBlockReason, "有响应时允许保存")

        let saved = model.saveDraftResponseExample()
        XCTAssertTrue(saved)
        XCTAssertEqual(model.message, "已保存为示例：示例 1")
        XCTAssertEqual(model.draftExamples.count, 1)
        let example = try XCTUnwrap(model.draftExamples.first)
        XCTAssertEqual(example.name, "示例 1")
        XCTAssertEqual(example.statusCode, 200)
        XCTAssertEqual(example.statusText, "OK")
        XCTAssertEqual(example.bodyText, "{\"id\":1,\"name\":\"Ada\"}")
        XCTAssertEqual(example.bodyKind, .json)
        XCTAssertFalse(example.bodyTruncated)
        XCTAssertEqual(example.requestMethod, "POST")
        XCTAssertTrue(example.requestURL?.contains("api.test/users") ?? false)
        XCTAssertFalse(example.requestURL?.contains("abc123") ?? true, "URL 里的敏感 query 值脱敏")
        XCTAssertFalse(example.headers.contains { $0.name == "Set-Cookie" }, "Set-Cookie 不保存")
        XCTAssertEqual(example.omittedSensitiveHeaderCount, 1)
        XCTAssertEqual(model.selectedResponseExampleID, example.id, "保存后选中新示例")
        XCTAssertEqual(model.responseExamplePresentation?.id, example.id)

        // 已写进集合树并落盘
        let persisted = try XCTUnwrap(model.findRequest(id: model.draftID))
        XCTAssertEqual(persisted.examples, [example])

        // 断开重开项目仍在
        let requestID = model.draftID
        let reopened = makeModel(root)
        let reloaded = try XCTUnwrap(reopened.findRequest(id: requestID))
        let reloadedExample = try XCTUnwrap(reloaded.examples.first)
        XCTAssertEqual(reloaded.examples.count, 1)
        XCTAssertEqual(reloadedExample.id, example.id)
        XCTAssertEqual(reloadedExample.name, example.name)
        XCTAssertEqual(reloadedExample.statusCode, example.statusCode)
        XCTAssertEqual(reloadedExample.headers, example.headers)
        XCTAssertEqual(reloadedExample.bodyText, example.bodyText)
        XCTAssertEqual(reloadedExample.bodyByteCount, example.bodyByteCount)
        XCTAssertEqual(reloadedExample.requestMethod, example.requestMethod)
        XCTAssertEqual(reloadedExample.requestURL, example.requestURL)
        XCTAssertEqual(reloadedExample.savedAt.timeIntervalSince1970, example.savedAt.timeIntervalSince1970, accuracy: 1, "项目 JSON 的 ISO8601 时间精确到秒")
        reopened.selectedRequestIDs = [requestID]
        XCTAssertEqual(reopened.draftExamples.map(\.id), [example.id])
        XCTAssertNil(reopened.selectedResponseExampleID, "换请求后不保留旧的选中")
    }

    func testSaveUsesGivenNameAndSecondSaveGetsNextDefaultName() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        await sendAndWait(model)

        XCTAssertTrue(model.saveDraftResponseExample(name: "  成功响应  "))
        XCTAssertEqual(model.draftExamples.map(\.name), ["成功响应"])
        XCTAssertEqual(model.message, "已保存为示例：成功响应")

        XCTAssertTrue(model.saveDraftResponseExample())
        XCTAssertTrue(model.saveDraftResponseExample())
        XCTAssertEqual(model.draftExamples.map(\.name), ["成功响应", "示例 1", "示例 2"])
    }

    func testSaveBlockedWhenThereIsNoResponse() {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        XCTAssertEqual(model.responseExampleBlockReason, "还没有响应，先发送一次请求")
        XCTAssertFalse(model.saveDraftResponseExample())
        XCTAssertEqual(model.message, "还没有响应，先发送一次请求")
        XCTAssertTrue(model.draftExamples.isEmpty)
    }

    func testSaveBlockedWhileSending() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        var slow = HistoryStubURLProtocol.Stub()
        slow.delay = 0.8
        HistoryStubURLProtocol.reset(slow)
        model.send()
        let started = await waitUntil { model.isSending }
        XCTAssertTrue(started)
        XCTAssertEqual(model.responseExampleBlockReason, "请求进行中，等响应完成后再保存示例")
        XCTAssertFalse(model.saveDraftResponseExample())
        XCTAssertEqual(model.message, "请求进行中，等响应完成后再保存示例")
        model.cancel()
    }

    func testSaveBlockedWhenRequestFailed() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        HistoryStubURLProtocol.reset(.init(error: URLError(.cannotConnectToHost)))
        model.send()
        let finished = await waitUntil { !model.isSending && model.responseError != nil }
        XCTAssertTrue(finished)
        XCTAssertEqual(model.responseExampleBlockReason, "请求没有成功，没有可保存的响应")
        XCTAssertFalse(model.saveDraftResponseExample())
        XCTAssertTrue(model.draftExamples.isEmpty)
    }

    func testSaveBlockedForSSEAndWebSocketModes() {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftRequestMode = .sse
        XCTAssertEqual(model.responseExampleBlockReason, "SSE 事件流不能保存为响应示例")
        XCTAssertFalse(model.saveDraftResponseExample())
        XCTAssertEqual(model.message, "SSE 事件流不能保存为响应示例")

        model.draftRequestMode = .websocket
        XCTAssertEqual(model.responseExampleBlockReason, "WebSocket 消息不能保存为响应示例")
        XCTAssertFalse(model.saveDraftResponseExample())
        XCTAssertEqual(model.message, "WebSocket 消息不能保存为响应示例")
        XCTAssertTrue(model.draftExamples.isEmpty)
    }

    func testSaveBlockedWhenDraftRequestIsNotInAnyCollection() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        await sendAndWait(model)
        model.draftID = UUID() // 模拟草稿已不在集合树里
        XCTAssertFalse(model.saveDraftResponseExample())
        XCTAssertEqual(model.message, "当前请求不在任何集合里，未能保存示例")
        XCTAssertTrue(model.draftExamples.isEmpty)
    }

    func testSaveEvictsOldestBeyondLimitAndReportsIt() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        await sendAndWait(model)
        // 预置 20 条旧示例（savedAt 递增，最旧的是「示例 1」）
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        model.draftExamples = (1...20).map { index in
            ResponseExample(
                name: "旧 \(index)",
                savedAt: base.addingTimeInterval(Double(index)),
                statusCode: 200,
                bodyText: "old-\(index)"
            )
        }
        XCTAssertTrue(model.saveDraftResponseExample())
        XCTAssertEqual(model.draftExamples.count, 20, "仍保持 20 条上限")
        XCTAssertFalse(model.draftExamples.contains { $0.name == "旧 1" }, "最旧的被淘汰")
        XCTAssertTrue(model.draftExamples.contains { $0.name == "旧 2" })
        XCTAssertEqual(model.draftExamples.last?.name, "示例 1", "新增的排在最后（savedAt 最新）")
        XCTAssertEqual(model.message, "已保存为示例：示例 1（超出上限，已自动淘汰最旧的 1 条）")
        let persisted = try XCTUnwrap(model.findRequest(id: model.draftID))
        XCTAssertEqual(persisted.examples.count, 20)
        XCTAssertFalse(persisted.examples.contains { $0.name == "旧 1" })
    }

    func testSaveHandlesBinaryResponseAsMetadataPlaceholder() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        await sendAndWait(model, stub: .init(statusCode: 200, headers: ["Content-Type": "image/png"], body: png))
        XCTAssertNil(model.responseExampleBlockReason)
        XCTAssertTrue(model.saveDraftResponseExample())
        let example = try XCTUnwrap(model.draftExamples.first)
        XCTAssertEqual(example.bodyKind, .image)
        XCTAssertEqual(example.bodyText, "")
        XCTAssertEqual(example.bodyByteCount, png.count)
        let presentation = try XCTUnwrap(model.responseExamplePresentation)
        XCTAssertNotNil(presentation.bodyPlaceholder)
        XCTAssertFalse(presentation.canCopyBody)
    }

    func testGraphQLResponseCanStillBeSaved() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        await sendAndWait(model)
        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "{ me { id } }"
        XCTAssertNil(model.responseExampleBlockReason, "GraphQL 走普通 HTTP，可以保存")
        XCTAssertTrue(model.saveDraftResponseExample())
        XCTAssertEqual(model.draftExamples.count, 1)
    }

    // MARK: - 删除 / 重命名 / 选中 / 撤销

    func testDeleteRenameSelectAndUndoRedoKeepDraftAndCollectionInSync() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        await sendAndWait(model)
        XCTAssertTrue(model.saveDraftResponseExample())
        let first = try XCTUnwrap(model.draftExamples.first)

        // 重命名
        XCTAssertTrue(model.renameResponseExample(id: first.id, name: "  成功  "))
        XCTAssertEqual(model.draftExamples.map(\.name), ["成功"])
        XCTAssertEqual(model.message, "已重命名为「成功」")
        XCTAssertEqual(model.findRequest(id: model.draftID)?.examples.map(\.name), ["成功"])
        // 空名字 / 不存在的 id 拒绝
        XCTAssertFalse(model.renameResponseExample(id: first.id, name: "   "))
        XCTAssertEqual(model.message, "示例名不能为空")
        XCTAssertFalse(model.renameResponseExample(id: UUID(), name: "x"))
        XCTAssertEqual(model.message, "这条示例已经不在了")
        XCTAssertEqual(model.draftExamples.map(\.name), ["成功"])

        // 选中 / 取消选中 / 不存在的 id 忽略
        model.selectResponseExample(id: nil)
        XCTAssertNil(model.selectedResponseExampleID)
        XCTAssertEqual(model.responseExamplePresentation?.name, "成功", "没选时展示第一条")
        model.selectResponseExample(id: first.id)
        XCTAssertEqual(model.selectedResponseExampleID, first.id)
        model.selectResponseExample(id: UUID())
        XCTAssertEqual(model.selectedResponseExampleID, first.id, "不存在的 id 不改变选中")

        // 再加一条，删除第一条 → 选中回落到剩下的
        XCTAssertTrue(model.saveDraftResponseExample())
        XCTAssertEqual(model.draftExamples.count, 2)
        XCTAssertTrue(model.deleteResponseExample(id: first.id))
        XCTAssertEqual(model.draftExamples.map(\.name), ["示例 1"])
        XCTAssertEqual(model.selectedResponseExampleID, model.draftExamples.first?.id)
        XCTAssertEqual(model.findRequest(id: model.draftID)?.examples.map(\.name), ["示例 1"])
        XCTAssertFalse(model.deleteResponseExample(id: first.id), "已删除的再删返回 false")

        // 撤销 → 回到两条；重做 → 回到一条（草稿示例跟着集合树同步）
        XCTAssertTrue(model.canUndo)
        model.undo()
        XCTAssertEqual(model.draftExamples.count, 2)
        XCTAssertEqual(model.findRequest(id: model.draftID)?.examples.count, 2)
        model.redo()
        XCTAssertEqual(model.draftExamples.count, 1)
        XCTAssertEqual(model.draftExamples.first?.name, "示例 1")
    }

    func testUndoOfSaveRemovesExampleFromDraftAndCollection() async throws {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        await sendAndWait(model)
        XCTAssertTrue(model.saveDraftResponseExample())
        XCTAssertEqual(model.draftExamples.count, 1)
        XCTAssertTrue(model.canUndo)
        model.undo()
        XCTAssertTrue(model.draftExamples.isEmpty, "撤销保存示例：草稿里的示例也撤回")
        XCTAssertEqual(model.findRequest(id: model.draftID)?.examples, [])
        XCTAssertNil(model.selectedResponseExampleID)
    }

    func testSwitchingRequestsShowsEachRequestsOwnExamples() async throws {
        let root = makeTemporaryDirectory()
        let existing = APIRequest(name: "已有示例", method: .get, url: "https://api.test/a", examples: [
            ResponseExample(name: "旧示例", statusCode: 201, bodyText: "ok")
        ])
        let other = APIRequest(name: "空请求", method: .get, url: "https://api.test/b")
        let model = try openProject(root, requests: [existing, other])
        model.selectedRequestIDs = [existing.id]
        XCTAssertEqual(model.draftExamples.map(\.name), ["旧示例"])
        XCTAssertNil(model.selectedResponseExampleID)

        model.selectedRequestIDs = [other.id]
        XCTAssertEqual(model.draftExamples, [])
        XCTAssertNil(model.responseExamplePresentation)

        model.selectedRequestIDs = [existing.id]
        XCTAssertEqual(model.draftExamples.map(\.name), ["旧示例"])
        model.selectResponseExample(id: UUID())
        XCTAssertEqual(model.responseExamplePresentation?.name, "旧示例", "未知选中回退第一条")
    }

    // MARK: - ResponseExamplePresentation（纯逻辑）

    func testDefaultExampleNameSkipsUsedNumbersAndFollowsLanguage() {
        XCTAssertEqual(ResponseExampleSupport.defaultExampleName(existing: []), "示例 1")
        let used = [
            ResponseExample(name: "示例 1", statusCode: 200),
            ResponseExample(name: "示例 3", statusCode: 200)
        ]
        XCTAssertEqual(ResponseExampleSupport.defaultExampleName(existing: used), "示例 2", "跳过占用的编号")
        XCTAssertEqual(ResponseExampleSupport.defaultExampleName(existing: [ResponseExample(name: "自定义", statusCode: 200)]), "示例 1")

        L10n.setLanguageOverride(.english)
        XCTAssertEqual(ResponseExampleSupport.defaultExampleName(existing: []), "Example 1")
        XCTAssertEqual(ResponseExampleSupport.defaultExampleName(existing: [ResponseExample(name: "Example 1", statusCode: 200)]), "Example 2")
    }

    func testPresentationFormatsStatusSizeNotesAndRequestLine() {
        let savedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let example = ResponseExample(
            name: "大响应",
            savedAt: savedAt,
            statusCode: 200,
            statusText: "OK",
            headers: [ResponseExampleHeader(name: "Content-Type", value: "application/json")],
            omittedSensitiveHeaderCount: 2,
            contentType: "application/json; charset=utf-8",
            bodyKind: .json,
            bodyText: "{\"ok\":true}",
            bodyTruncated: true,
            bodyByteCount: 40960,
            requestMethod: "GET",
            requestURL: "https://api.test/users?api_key=••••"
        )
        let now = savedAt.addingTimeInterval(30)
        let info = ResponseExampleSupport.present(example, now: now)
        XCTAssertEqual(info.id, example.id)
        XCTAssertEqual(info.name, "大响应")
        XCTAssertEqual(info.statusText, "200 OK")
        XCTAssertEqual(info.statusCode, 200)
        XCTAssertEqual(info.sizeText, "40.0 KB")
        XCTAssertEqual(info.savedAtText, HistoryFormatting.timeText(savedAt, now: now))
        XCTAssertEqual(info.requestLine, "GET https://api.test/users?api_key=••••")
        XCTAssertEqual(info.contentTypeText, "application/json; charset=utf-8")
        XCTAssertEqual(info.bodyText, "{\"ok\":true}")
        XCTAssertTrue(info.canCopyBody)
        XCTAssertNil(info.bodyPlaceholder)
        XCTAssertEqual(info.truncationNote, "响应体超过 16.0 KB，只保存了前 11 B（原始 40.0 KB）")
        XCTAssertEqual(info.omittedHeaderNote, "未保存 2 个敏感响应头（如 Set-Cookie / Authorization）")
        XCTAssertEqual(info.headers, [ResponseExampleHeader(name: "Content-Type", value: "application/json")])
    }

    func testPresentationPlaceholdersForBinaryImageAndEmptyBody() {
        let binary = ResponseExample(
            name: "下载",
            statusCode: 200,
            bodyKind: .binary,
            bodyText: "",
            bodyByteCount: 2048,
            requestMethod: "GET",
            requestURL: nil
        )
        let binaryInfo = ResponseExampleSupport.present(binary)
        XCTAssertEqual(binaryInfo.statusText, "200", "没有 statusText 时只显示状态码")
        XCTAssertEqual(binaryInfo.sizeText, "2.0 KB")
        XCTAssertEqual(binaryInfo.bodyPlaceholder, "二进制响应只保存了元信息（2.0 KB），未保存内容")
        XCTAssertFalse(binaryInfo.canCopyBody)
        XCTAssertNil(binaryInfo.truncationNote)
        XCTAssertNil(binaryInfo.omittedHeaderNote)
        XCTAssertEqual(binaryInfo.requestLine, "GET")

        let image = ResponseExample(name: "图", statusCode: 200, bodyKind: .image, bodyByteCount: 512)
        XCTAssertEqual(ResponseExampleSupport.present(image).bodyPlaceholder, "图片响应只保存了元信息（512 B），未保存图片内容")

        let empty = ResponseExample(name: "空", statusCode: 204, bodyKind: .text, bodyText: "")
        let emptyInfo = ResponseExampleSupport.present(empty)
        XCTAssertEqual(emptyInfo.bodyPlaceholder, "响应体为空")
        XCTAssertNil(emptyInfo.requestLine, "方法 / URL 都没有时没有请求行")
    }

    func testResolveFallsBackToFirstExample() {
        let first = ResponseExample(name: "一", statusCode: 200, bodyText: "a")
        let second = ResponseExample(name: "二", statusCode: 200, bodyText: "b")
        XCTAssertNil(ResponseExampleSupport.resolve(examples: [], selectedID: nil))
        XCTAssertEqual(ResponseExampleSupport.resolve(examples: [first, second], selectedID: nil)?.name, "一")
        XCTAssertEqual(ResponseExampleSupport.resolve(examples: [first, second], selectedID: second.id)?.name, "二")
        XCTAssertEqual(ResponseExampleSupport.resolve(examples: [first, second], selectedID: UUID())?.name, "一", "未知 id 回退第一条")
    }

    func testPresentationStringsAreLocalizedToEnglish() {
        L10n.setLanguageOverride(.english)
        let example = ResponseExample(
            name: "Big",
            statusCode: 404,
            statusText: "Not Found",
            omittedSensitiveHeaderCount: 1,
            contentType: "application/json",
            bodyKind: .json,
            bodyText: "{\"e\":1}",
            bodyTruncated: true,
            bodyByteCount: 4096,
            requestMethod: "GET",
            requestURL: "https://api.test/x"
        )
        let info = ResponseExampleSupport.present(example)
        XCTAssertEqual(info.statusText, "404 Not Found")
        XCTAssertEqual(info.truncationNote, "The response body exceeded 16.0 KB; only the first 7 B (of 4.0 KB) was saved")
        XCTAssertEqual(info.omittedHeaderNote, "1 sensitive response header(s) (e.g. Set-Cookie, Authorization) were not saved")
        let binary = ResponseExampleSupport.present(ResponseExample(name: "Bin", statusCode: 200, bodyKind: .binary, bodyByteCount: 100))
        XCTAssertEqual(binary.bodyPlaceholder, "Binary responses keep metadata only (100 B); the content was not saved")
        let empty = ResponseExampleSupport.present(ResponseExample(name: "Empty", statusCode: 204, bodyKind: .text, bodyText: ""))
        XCTAssertEqual(empty.bodyPlaceholder, "The response body is empty")
        for text in [info.truncationNote, info.omittedHeaderNote, binary.bodyPlaceholder, empty.bodyPlaceholder].compactMap({ $0 }) {
            XCTAssertNil(text.range(of: "\\p{Han}", options: .regularExpression), "英文界面不应出现中文：\(text)")
        }
    }

    func testBlockReasonIsLocalizedToEnglish() {
        L10n.setLanguageOverride(.english)
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        XCTAssertEqual(model.responseExampleBlockReason, "No response yet — send the request first")
        model.draftRequestMode = .sse
        XCTAssertEqual(model.responseExampleBlockReason, "SSE event streams can't be saved as response examples")
        model.draftRequestMode = .websocket
        XCTAssertEqual(model.responseExampleBlockReason, "WebSocket messages can't be saved as response examples")
    }
}
