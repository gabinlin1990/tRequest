import XCTest
import Foundation
import TRequestCore
@testable import TRequestApp

/// 「GET 带请求体」提示方案（不进 libcurl）：App 侧接线——
/// 1. `AppModel.describe` 把 -1103 翻成双语人话（中 / 英），其它错误照旧；
/// 2. 发送失败（stub 抛 -1103）→ `responseError` / 历史里存的是人话；
/// 3. 提示条显示条件（`draftGETBodyLimitApplies`）跟着草稿方法 / body / 模式 / GraphQL 变；
/// 4. 「改为 POST 并发送」（`convertDraftToPostAndSend`）切方法 + 重发（请求真的是 POST、body 还在），非 GET / 发送中不动。
/// 全部临时目录 + URLProtocol stub，不连真实网络、不弹窗口。
@MainActor
final class GETBodyGuidanceTests: XCTestCase {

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
            .appendingPathComponent("trequest-app-getbody-tests-\(UUID().uuidString)", isDirectory: true)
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

    // MARK: - describe：-1103 → 双语人话；其它错误照旧

    func testDescribeMaps1103ToChineseAndEnglishGuidance() {
        let model = AppModel()
        let rejection = URLError(.dataLengthExceedsMaximum)   // NSURLErrorDomain -1103

        L10n.setLanguageOverride(.simplifiedChinese)
        XCTAssertEqual(model.describe(rejection), GETBodyLimit.messageChinese)

        L10n.setLanguageOverride(.english)
        XCTAssertEqual(model.describe(rejection), GETBodyLimit.messageEnglish)

        // 底层 CFNetwork -1103 包在 underlying 里也认
        let wrapped = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorUnknown,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: GETBodyLimit.cfNetworkErrorDomain, code: -1103)]
        )
        XCTAssertEqual(model.describe(wrapped), GETBodyLimit.messageEnglish)
    }

    func testDescribeLeavesOtherErrorsUnchanged() {
        let model = AppModel()
        let timedOut = URLError(.timedOut)
        XCTAssertEqual(model.describe(timedOut), timedOut.localizedDescription)
        XCTAssertEqual(model.describe(HTTPClientError.invalidURL("ftp://x")), HTTPClientError.invalidURL("ftp://x").description)
    }

    // MARK: - 发送失败（-1103）→ 响应区 / 历史文案都是人话

    func testSendFailureWith1103ShowsReadableMessageInResponseAndHistory() async {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/get-with-body"
        model.draftBodyKind = .json
        model.draftBodyText = "{\"a\":1}"

        HistoryStubURLProtocol.reset(.init(error: URLError(.dataLengthExceedsMaximum)))
        model.send()
        let failed = await waitUntil { !model.isSending && model.responseError != nil }
        XCTAssertTrue(failed, "stub 抛 -1103 后应以失败收尾")

        let expected = "请求失败：\(GETBodyLimit.messageChinese)"
        XCTAssertEqual(model.responseError, expected)
        XCTAssertEqual(model.historyEntries.first?.errorMessage, expected, "历史里的失败原因同样是可读人话")
        XCTAssertTrue(model.responseError?.contains("POST") ?? false)
        XCTAssertTrue(model.responseError?.contains("cURL") ?? false)
    }

    // MARK: - 提示条显示条件（draftGETBodyLimitApplies）

    func testDraftFlagFollowsMethodBodyAndMode() {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/thing"

        // 默认新请求：GET、无请求体 → 不提示
        XCTAssertEqual(model.draftMethod, .get)
        XCTAssertFalse(model.draftGETBodyLimitApplies)

        // GET + JSON 请求体 → 提示
        model.draftBodyKind = .json
        model.draftBodyText = "{\"a\":1}"
        XCTAssertTrue(model.draftGETBodyLimitApplies)

        // 改成 POST → 不提示；改回 GET → 又提示
        model.draftMethod = .post
        XCTAssertFalse(model.draftGETBodyLimitApplies)
        model.draftMethod = .get
        XCTAssertTrue(model.draftGETBodyLimitApplies)

        // 清空请求体 → 不再提示
        model.draftBodyKind = .none
        XCTAssertFalse(model.draftGETBodyLimitApplies)

        // 文本请求体也算
        model.draftBodyKind = .text
        model.draftBodyText = "hello"
        XCTAssertTrue(model.draftGETBodyLimitApplies)

        // 表单：有启用的字段 → 带请求体；全是禁用条目 → 不算
        model.draftBodyKind = .form
        model.draftFormItems = [KeyValueItem(key: "a", value: "1")]
        XCTAssertTrue(model.draftGETBodyLimitApplies)
        model.draftFormItems = [KeyValueItem(key: "a", value: "1", enabled: false)]
        XCTAssertFalse(model.draftGETBodyLimitApplies)

        // SSE / WebSocket 不发请求体 → 不提示
        model.draftBodyKind = .text
        model.draftBodyText = "hello"
        model.draftRequestMode = .sse
        XCTAssertFalse(model.draftGETBodyLimitApplies)
        model.draftRequestMode = .websocket
        XCTAssertFalse(model.draftGETBodyLimitApplies)
        model.draftRequestMode = .http
        XCTAssertTrue(model.draftGETBodyLimitApplies)

        // GraphQL（GET）→ 提示；GraphQL + POST → 不提示
        model.draftBodyKind = .none
        model.draftGraphQLEnabled = true
        model.draftGraphQLQuery = "{ viewer { id } }"
        XCTAssertTrue(model.draftGETBodyLimitApplies)
        model.draftMethod = .post
        XCTAssertFalse(model.draftGETBodyLimitApplies)
    }

    // MARK: - 「改为 POST 并发送」

    func testConvertDraftToPostAndSendSwitchesMethodAndResendsWithBody() async {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/get-with-body"
        model.draftBodyKind = .json
        model.draftBodyText = "{\"a\":1}"
        XCTAssertEqual(model.draftMethod, .get)
        XCTAssertTrue(model.draftGETBodyLimitApplies)

        let stub = HistoryStubURLProtocol.Stub(statusCode: 200, headers: ["Content-Type": "application/json"], body: Data("{\"ok\":true}".utf8))
        HistoryStubURLProtocol.reset(stub)

        model.convertDraftToPostAndSend()
        XCTAssertEqual(model.draftMethod, .post, "方法立刻切成 POST")
        XCTAssertFalse(model.draftGETBodyLimitApplies, "切完提示条就消失")
        let finished = await waitUntil { !model.isSending && model.response != nil }
        XCTAssertTrue(finished, "改 POST 后应立刻发出并拿到响应")
        XCTAssertEqual(model.response?.statusCode, 200)
        XCTAssertNil(model.responseError)

        let sent = HistoryStubURLProtocol.requests
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.last?.httpMethod, "POST", "重发出去的是 POST")
        XCTAssertEqual(model.draftRequest().body, .raw(text: "{\"a\":1}", contentType: "application/json"), "请求体没丢")
    }

    func testConvertDraftToPostAndSendIsNoOpForNonGet() {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/post"
        model.draftMethod = .post
        model.draftBodyKind = .json
        model.draftBodyText = "{}"

        HistoryStubURLProtocol.reset()
        model.convertDraftToPostAndSend()
        XCTAssertEqual(model.draftMethod, .post)
        XCTAssertFalse(model.isSending)
        XCTAssertTrue(HistoryStubURLProtocol.requests.isEmpty, "不是 GET 时什么都不做（不发请求）")
    }

    // MARK: - 复制为 cURL：GET 带 body 的草稿生成显式 -X GET + body（供「复制为 cURL」按钮用）

    func testCurlGenerationForGetWithBodyIncludesMethodAndBody() {
        let root = makeTemporaryDirectory()
        let model = makeModel(root)
        model.newRequest()
        model.draftURL = "https://api.test/get-with-body"
        model.draftBodyKind = .json
        model.draftBodyText = "{\"a\":1}"

        let command = model.curlGeneration(for: model.draftRequest()).command
        XCTAssertTrue(command.contains("-X GET"), command)
        XCTAssertTrue(command.contains("-d '{\"a\":1}'"), command)
        XCTAssertTrue(command.contains("Content-Type: application/json"), command)
    }
}
