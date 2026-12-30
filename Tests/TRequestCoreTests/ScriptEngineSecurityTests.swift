import XCTest
import JavaScriptCore
@testable import TRequestCore

/// 安全审计 M4：脚本沙箱 fail-closed（超时保护不可用就拒绝执行）、源码长度上限、日志总长度上限；
/// 以及脚本桥接与主路径共用的请求头校验（`HTTPHeaderValidation`）。
final class ScriptEngineSecurityTests: XCTestCase {

    private func makeRequest() -> ScriptRequest {
        ScriptRequest(method: "GET", url: "https://api.test/x")
    }

    // MARK: - 超时保护不可用 → 拒绝执行（fail-closed）

    func testUnavailableTimeoutEnforcerRefusesToRunScript() {
        let result = ScriptEngine.runPreRequest(
            script: "context.set('ran', 'yes');",
            request: makeRequest(),
            timeoutEnforcer: .unavailable
        )
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertTrue(result.error?.message.contains("脚本超时保护") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.error?.message.contains("已拒绝执行") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.context.isEmpty, "脚本没有执行：\(result.context)")
        XCTAssertFalse(result.requestModified)
        XCTAssertTrue(result.logs.isEmpty)
    }

    func testArmFailureRefusesToRunScript() {
        let armFails = ScriptTimeoutEnforcer(isAvailable: { true }, arm: { _, _ in false }, disarm: { _ in })
        let result = ScriptEngine.runPreRequest(
            script: "context.set('ran', 'yes');",
            request: makeRequest(),
            timeoutEnforcer: armFails
        )
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertTrue(result.error?.message.contains("无法启用脚本超时保护") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.context.isEmpty, "arm 失败同样拒绝执行：\(result.context)")
    }

    func testPostResponseAlsoFailsClosed() {
        let snapshot = ScriptResponseSnapshot(statusCode: 200, headers: [:], durationMs: 1, bodyText: "{}", bodyByteCount: 2)
        let result = ScriptEngine.runPostResponse(
            script: "context.set('ran', 'yes'); assert.isOk();",
            response: snapshot,
            timeoutEnforcer: .unavailable
        )
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertTrue(result.error?.message.contains("已拒绝执行") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.context.isEmpty)
        XCTAssertTrue(result.assertions.isEmpty, "脚本没跑，断言也不该产生")
    }

    func testOptOutRunsWithoutTimeoutEnforcement() {
        // 明确关掉 requireTimeoutEnforcement（只在知道自己在做什么时用）：无超时保护也照常执行
        let result = ScriptEngine.runPreRequest(
            script: "context.set('ran', 'yes');",
            request: makeRequest(),
            limits: ScriptLimits(requireTimeoutEnforcement: false),
            timeoutEnforcer: .unavailable
        )
        XCTAssertNil(result.error, result.error?.message ?? "")
        XCTAssertEqual(result.context["ran"], "yes")
    }

    func testNormalSystemPathStillRunsAndTimesOut() throws {
        let ok = ScriptEngine.runPreRequest(script: "context.set('ran', 'yes');", request: makeRequest())
        XCTAssertNil(ok.error, ok.error?.message ?? "")
        XCTAssertEqual(ok.context["ran"], "yes")

        try XCTSkipUnless(ScriptEngine.supportsExecutionTimeout, "当前系统没有超时符号，跳过死循环测试")
        let timedOut = ScriptEngine.runPreRequest(
            script: "while (true) {}",
            request: makeRequest(),
            limits: ScriptLimits(timeoutMs: 150),
            timeoutEnforcer: .system
        )
        XCTAssertEqual(timedOut.error?.kind, .timeout)
        XCTAssertLessThan(timedOut.durationMs, 5000)
    }

    // MARK: - 源码长度上限

    func testOverlongScriptIsRejected() {
        let script = "context.set('ran', 'yes');" + String(repeating: " ", count: 50)
        let result = ScriptEngine.runPreRequest(
            script: script,
            request: makeRequest(),
            limits: ScriptLimits(maxScriptCharacters: 30)
        )
        XCTAssertEqual(result.error?.kind, .runtime)
        XCTAssertTrue(result.error?.message.contains("脚本过长") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.error?.message.contains("已拒绝执行") ?? false, result.error?.message ?? "")
        XCTAssertTrue(result.context.isEmpty, "超长脚本不执行：\(result.context)")
    }

    func testDefaultScriptLengthLimitIs200KCharacters() {
        XCTAssertEqual(ScriptLimits.default.maxScriptCharacters, 200_000)
        XCTAssertEqual(ScriptLimits.default.maxLogTotalCharacters, 20_000)
        XCTAssertTrue(ScriptLimits.default.requireTimeoutEnforcement)
        XCTAssertEqual(ScriptLimits.default.timeoutMs, 2000)

        // 刚好没超 → 正常跑
        let atLimit = "context.set('ok','1');" + String(repeating: " ", count: 200_000 - "context.set('ok','1');".count)
        XCTAssertEqual(atLimit.unicodeScalars.count, 200_000)
        let ok = ScriptEngine.runPreRequest(script: atLimit, request: makeRequest())
        XCTAssertNil(ok.error, ok.error?.message ?? "")
        XCTAssertEqual(ok.context["ok"], "1")

        // 超一个字符 → 拒绝
        let over = atLimit + " "
        let rejected = ScriptEngine.runPreRequest(script: over, request: makeRequest())
        XCTAssertTrue(rejected.error?.message.contains("脚本过长（200001 字符，上限 200000 字符）") ?? false, rejected.error?.message ?? "")
        XCTAssertTrue(rejected.context.isEmpty)
    }

    // MARK: - 日志总长度上限

    func testTotalLogCharactersCap() {
        let limits = ScriptLimits(maxLogEntries: 1000, maxLogCharacters: 100, maxLogTotalCharacters: 200)
        let script = "for (var i = 0; i < 30; i++) { console.log('0123456789'); }"
        let result = ScriptEngine.runPreRequest(script: script, request: makeRequest(), limits: limits)
        XCTAssertNil(result.error, result.error?.message ?? "")
        let entries = result.logs.filter { $0 == "0123456789" }
        XCTAssertEqual(entries.count, 20, "200 字符上限内最多 20 条 10 字符日志：\(result.logs.count)")
        XCTAssertEqual(result.logs.count, 21, "超限后只补一条省略提示，后续不再追加")
        XCTAssertTrue(result.logs.last?.contains("日志总长度已达上限（200 字符）") ?? false, result.logs.last ?? "")
    }

    // MARK: - 请求头校验（与主路径共用）

    func testScriptSetHeaderRejectsInvalidNamesAndControlCharacters() {
        let spaceName = ScriptEngine.runPreRequest(script: "request.setHeader('X Bad', '1');", request: makeRequest())
        XCTAssertEqual(spaceName.error?.kind, .runtime)
        XCTAssertTrue(spaceName.error?.message.contains("非法字符") ?? false, spaceName.error?.message ?? "")

        let colonName = ScriptEngine.runPreRequest(script: "request.setHeader('X:Bad', '1');", request: makeRequest())
        XCTAssertEqual(colonName.error?.kind, .runtime)
        XCTAssertTrue(colonName.error?.message.contains("非法字符") ?? false, colonName.error?.message ?? "")

        let controlValue = ScriptEngine.runPreRequest(
            script: "request.setHeader('X-A', 'a' + String.fromCharCode(1) + 'b');",
            request: makeRequest()
        )
        XCTAssertEqual(controlValue.error?.kind, .runtime)
        XCTAssertTrue(controlValue.error?.message.contains("非法控制字符") ?? false, controlValue.error?.message ?? "")

        let ok = ScriptEngine.runPreRequest(script: "request.setHeader('X-A', 'ok');", request: makeRequest())
        XCTAssertNil(ok.error, ok.error?.message ?? "")
        XCTAssertEqual(ok.request.headers, [ScriptHeader(name: "X-A", value: "ok")])
    }

    // MARK: - ScriptLimits 解码容错

    func testScriptLimitsDecodingToleratesMissingNewFields() throws {
        let decoded = try JSONCoding.decode(ScriptLimits.self, from: Data("{}".utf8))
        XCTAssertEqual(decoded, ScriptLimits.default)
        XCTAssertTrue(decoded.requireTimeoutEnforcement)
        XCTAssertEqual(decoded.maxScriptCharacters, 200_000)
        XCTAssertEqual(decoded.maxLogTotalCharacters, 20_000)

        let custom = ScriptLimits(timeoutMs: 500, maxScriptCharacters: 1234, requireTimeoutEnforcement: false)
        let roundTripped = try JSONCoding.decode(ScriptLimits.self, from: JSONCoding.encode(custom))
        XCTAssertEqual(roundTripped, custom)
    }
}
