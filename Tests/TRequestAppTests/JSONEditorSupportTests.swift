import XCTest
import TRequestCore
@testable import TRequestApp

/// JSON 编辑器 / 响应体查看器的 App 侧纯逻辑：
/// 请求体 JSON 校验状态（`DraftBodyJSONStatus`）、响应展示阈值（`AppModel.bodyPreviewLimit` /
/// `AppModel.responseDisplay`）、另存为的默认文件名与 MIME 归类。
@MainActor
final class JSONEditorSupportTests: XCTestCase {

    // MARK: - 请求体 JSON 校验状态

    override func setUp() {
        super.setUp()
        L10n.setLanguageOverride(.simplifiedChinese)
    }

    func testEmptyOrWhitespaceBodyHasEmptyStatusAndNoMessage() {
        XCTAssertEqual(DraftBodyJSONStatus.evaluate(""), .empty)
        XCTAssertEqual(DraftBodyJSONStatus.evaluate("  \n\t "), .empty)
        XCTAssertNil(DraftBodyJSONStatus.evaluate("").message)
    }

    func testValidJSONHasValidStatus() {
        let status = DraftBodyJSONStatus.evaluate(#"{"a": 1, "b": [true, null]}"#)
        XCTAssertEqual(status, .valid)
        XCTAssertEqual(status.message, "JSON 有效")
    }

    func testInvalidJSONCarriesLineMessage() {
        let status = DraftBodyJSONStatus.evaluate("{\n  \"a\": 1,\n}")
        guard case .invalid(let message, let line, let column) = status else {
            return XCTFail("应该是非法状态")
        }
        XCTAssertEqual(message, "结尾多了一个逗号")
        XCTAssertEqual(line, 3)
        XCTAssertEqual(column, 1)
        XCTAssertEqual(status.message, "第 3 行：结尾多了一个逗号")
    }

    func testVariablePlaceholdersSwitchToPlaceholderStatusInsteadOfError() {
        // 含 {{var}} 的请求体一定是「非法 JSON」，但编辑器应提示占位符而不是报错
        XCTAssertEqual(DraftBodyJSONStatus.evaluate(#"{"url": "{{baseUrl}}/users"}"#), .containsVariables)
        XCTAssertEqual(DraftBodyJSONStatus.evaluate(#"{"id": {{id}}}"#), .containsVariables)
        XCTAssertEqual(DraftBodyJSONStatus.evaluate("{{"), .containsVariables)
        XCTAssertEqual(DraftBodyJSONStatus.evaluate(#"{"url": "{{baseUrl}}"}"#).message, "含变量占位符，暂不校验")
    }

    // MARK: - 阈值

    func testBodyPreviewLimitIs200kAndMatchesCoreDefault() {
        XCTAssertEqual(AppModel.bodyPreviewLimit, 200_000)
        XCTAssertEqual(AppModel.bodyPreviewLimit, ResponseBodyDisplay.defaultCharacterLimit)
    }

    // MARK: - AppModel 响应展示：按需分类 / 懒文本 / 懒解析（默认不解析）

    private func makeResponse(headers: [String: String], body: String) -> HTTPResponse {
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

    func testResponseDisplayIsLazyAndClearsWhenResponseChanges() {
        let model = AppModel()
        XCTAssertNil(model.responseDisplay)
        XCTAssertNil(model.responseTextView)

        let json = makeResponse(headers: ["Content-Type": "application/json"], body: #"{"b":2,"a":1}"#)
        model.response = json
        // P0-A：响应到达时不在 didSet 里预计算分类 / 文本 / Pretty
        XCTAssertNil(model.responseDisplay)
        XCTAssertNil(model.responseTextView)

        model.ensureResponseDisplayLoaded()
        XCTAssertEqual(model.responseDisplay?.kind, .json)
        XCTAssertEqual(model.responseDisplay?.isJSON, true)
        XCTAssertNil(model.responseTextView, "分类只读头 4 KB，不加载文本、不解析 JSON")
        XCTAssertLessThanOrEqual(json.body.totalBytesRead, ResponseBodyDisplay.sniffByteLimit)

        // 换响应：派生缓存清空，不沿用旧分类 / 旧文本
        model.loadResponseText(pretty: false)
        XCTAssertNotNil(model.responseTextView)
        model.response = makeResponse(headers: ["content-type": "text/plain"], body: "hello")
        XCTAssertNil(model.responseDisplay)
        XCTAssertNil(model.responseTextView)
        model.ensureResponseDisplayLoaded()
        XCTAssertEqual(model.responseDisplay?.kind, .text)
        XCTAssertEqual(model.responseDisplay?.isJSON, false)

        model.response = nil
        XCTAssertNil(model.responseDisplay)
        XCTAssertNil(model.responseTextView)
    }

    func testPrettyIsParsedOnlyWhenRequestedAndReplacesRawText() {
        let raw = #"{"b":2,"a":1}"#
        let model = AppModel()
        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: raw)
        model.ensureResponseDisplayLoaded()
        XCTAssertNil(model.responseTextView, "默认不解析 JSON：没切到 Pretty 之前不读文本")

        model.loadResponseText(pretty: false)
        XCTAssertEqual(model.responseTextView?.text, raw)
        XCTAssertEqual(model.responseTextView?.isPretty, false)
        XCTAssertEqual(model.responseTextView?.isTruncated, false)
        XCTAssertEqual(model.responseTextView?.prettyFailed, false)

        model.loadResponseText(pretty: true)
        XCTAssertEqual(model.responseTextView?.isPretty, true)
        XCTAssertEqual(model.responseTextView?.text, "{\n  \"b\": 2,\n  \"a\": 1\n}")
        XCTAssertEqual(model.responseTextView?.prettyFailed, false)

        // 切回 Raw：丢掉 Pretty 结果，重新读原文（同一时间只留一份文本）
        model.loadResponseText(pretty: false)
        XCTAssertEqual(model.responseTextView?.isPretty, false)
        XCTAssertEqual(model.responseTextView?.text, raw)
    }

    func testPrettyFallsBackToRawForInvalidJSON() {
        let raw = "{ not json"
        let model = AppModel()
        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: raw)
        model.loadResponseText(pretty: true)
        XCTAssertEqual(model.responseTextView?.text, raw, "非法 JSON 回退原文")
        XCTAssertEqual(model.responseTextView?.isPretty, false)
        XCTAssertEqual(model.responseTextView?.prettyFailed, true)
        // 再调一次不重复解析
        model.loadResponseText(pretty: true)
        XCTAssertEqual(model.responseTextView?.prettyFailed, true)
    }

    func testTruncatedJSONIsNotParsedAndOnlyReadsPrefix() throws {
        // 2 MB 的「声明为 JSON」的大文本：默认不解析，只读 limit×4 的前缀
        let big = "{\"data\":\"" + String(repeating: "x", count: 2 * 1024 * 1024) + "\"}"
        let response = makeResponse(headers: ["Content-Type": "application/json"], body: big)
        let model = AppModel()
        model.response = response
        model.ensureResponseDisplayLoaded()
        XCTAssertEqual(model.responseDisplay?.kind, .json)
        XCTAssertNil(model.responseTextView)

        model.loadResponseText(pretty: true)
        let state = try XCTUnwrap(model.responseTextView)
        XCTAssertTrue(state.isTruncated)
        XCTAssertFalse(state.isPretty, "被截断的 JSON 不格式化")
        XCTAssertFalse(state.prettyFailed, "截断属于「不做格式化」而不是解析失败")
        XCTAssertEqual(state.characterCount, AppModel.bodyPreviewLimit)
        XCTAssertTrue(state.isVirtualized, "200,000 字符超过 32k 阈值 → 虚拟化（正文落盘，不留内存）")
        XCTAssertEqual(state.text, "", "虚拟化状态不把正文留在内存")
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(state.displayFileURL), encoding: .utf8).count, AppModel.bodyPreviewLimit)
        XCTAssertEqual(state.totalByteCount, Data(big.utf8).count)
        XCTAssertLessThan(response.body.totalBytesRead, Data(big.utf8).count, "只读了前缀，没读 2 MB 全文")
        XCTAssertLessThanOrEqual(response.body.totalBytesRead, ResponseBodyDisplay.sniffByteLimit + AppModel.bodyPreviewLimit * 4)
    }

    func testLargePlainTextLoadsOnlyDisplayPrefix() {
        let size = 1024 * 1024
        let body = String(repeating: "a", count: size)
        let response = makeResponse(headers: ["Content-Type": "text/plain"], body: body)
        let model = AppModel()
        model.response = response
        model.ensureResponseDisplayLoaded()
        XCTAssertEqual(model.responseDisplay?.kind, .text)

        model.loadResponseText(pretty: false)
        XCTAssertEqual(model.responseTextView?.characterCount, AppModel.bodyPreviewLimit)
        XCTAssertEqual(model.responseTextView?.text, "", "大文本虚拟化：正文落盘，不常驻内存")
        XCTAssertNotNil(model.responseTextView?.displayFileURL)
        XCTAssertTrue(model.responseTextView?.isTruncated ?? false)
        XCTAssertEqual(model.responseTextView?.totalByteCount, size)
        XCTAssertEqual(response.body.totalBytesRead, ResponseBodyDisplay.sniffByteLimit + AppModel.bodyPreviewLimit * 4)
        XCTAssertLessThan(response.body.totalBytesRead, size)
    }

    func testImageAndBinaryResponsesNeverLoadText() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])
        let pngResponse = HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "image/png"],
            body: try! ResponseBody(data: png),
            durationMs: 1,
            byteCount: png.count,
            finalURL: nil
        )
        let model = AppModel()
        model.response = pngResponse
        model.ensureResponseDisplayLoaded()
        model.loadResponseText(pretty: true)
        XCTAssertEqual(model.responseDisplay?.kind, .image)
        XCTAssertNil(model.responseTextView)

        let binary = HTTPResponse(
            statusCode: 200,
            headers: ["Content-Type": "application/octet-stream"],
            body: try! ResponseBody(data: Data([0x00, 0x01, 0x02, 0x03])),
            durationMs: 1,
            byteCount: 4,
            finalURL: nil
        )
        model.response = binary
        model.ensureResponseDisplayLoaded()
        model.loadResponseText(pretty: false)
        XCTAssertEqual(model.responseDisplay?.kind, .binary)
        XCTAssertNil(model.responseTextView)
    }

    // MARK: - 下载进度文案

    func testDownloadProgressTextAndFraction() {
        let known = HTTPDownloadProgress(bytesReceived: 1_572_864, expectedBytes: 3_565_568)
        XCTAssertEqual(known.fraction ?? 0, 0.441, accuracy: 0.001)
        XCTAssertEqual(ResponsePanelView.downloadProgressText(known), "下载中 1.50 MB / 3.40 MB")

        let unknown = HTTPDownloadProgress(bytesReceived: 2048, expectedBytes: nil)
        XCTAssertNil(unknown.fraction)
        XCTAssertEqual(ResponsePanelView.downloadProgressText(unknown), "下载中 2.0 KB")

        let over = HTTPDownloadProgress(bytesReceived: 5000, expectedBytes: 4000)
        XCTAssertEqual(over.fraction, 1.0, "已收超过预期时 fraction 封顶 1")
        XCTAssertEqual(ResponsePanelView.downloadProgressText(over), "下载中 3.9 KB / 3.9 KB")
    }

    // MARK: - 另存为：MIME / 默认文件名

    func testMimeEssenceStripsParametersAndKeepsCaseInsensitiveValue() {
        XCTAssertEqual(ResponsePanelView.mimeEssence("application/json; charset=utf-8"), "application/json")
        XCTAssertEqual(ResponsePanelView.mimeEssence(" Text/HTML "), "text/html")
        XCTAssertNil(ResponsePanelView.mimeEssence(nil))
        XCTAssertNil(ResponsePanelView.mimeEssence("   "))
    }

    func testSuggestedSaveNameByContentType() {
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "application/json; charset=utf-8"), "response.json")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "application/problem+json"), "response.json")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "text/html"), "response.html")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "application/xml"), "response.xml")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "text/plain"), "response.txt")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "image/png"), "response.png")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: nil), "response.bin")
        XCTAssertEqual(ResponsePanelView.suggestedSaveName(for: "application/octet-stream"), "response.bin")
    }
}
