import XCTest
import TRequestCore
@testable import TRequestApp

/// JSON 编辑器 / 响应体查看器的 App 侧纯逻辑：
/// 请求体 JSON 校验状态（`DraftBodyJSONStatus`）、响应展示阈值（`AppModel.bodyPreviewLimit` /
/// `AppModel.responseDisplay`）、另存为的默认文件名与 MIME 归类。
@MainActor
final class JSONEditorSupportTests: XCTestCase {

    // MARK: - 请求体 JSON 校验状态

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

    // MARK: - AppModel.responseDisplay 跟着 response 更新

    private func makeResponse(headers: [String: String], body: String) -> HTTPResponse {
        let data = Data(body.utf8)
        return HTTPResponse(
            statusCode: 200,
            headers: headers,
            body: data,
            durationMs: 3,
            byteCount: data.count,
            finalURL: nil
        )
    }

    func testResponseDisplayFollowsResponseAndClearsWhenNil() {
        let model = AppModel()
        XCTAssertNil(model.responseDisplay)

        model.response = makeResponse(headers: ["Content-Type": "application/json"], body: #"{"b":2,"a":1}"#)
        let jsonDisplay = model.responseDisplay
        XCTAssertEqual(jsonDisplay?.kind, .json)
        XCTAssertEqual(jsonDisplay?.isJSON, true)
        XCTAssertEqual(jsonDisplay?.prettyText, "{\n  \"b\": 2,\n  \"a\": 1\n}")

        model.response = makeResponse(headers: ["content-type": "text/plain"], body: "hello")
        XCTAssertEqual(model.responseDisplay?.kind, .text)
        XCTAssertEqual(model.responseDisplay?.isJSON, false)
        XCTAssertNil(model.responseDisplay?.prettyText)

        model.response = nil
        XCTAssertNil(model.responseDisplay)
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
